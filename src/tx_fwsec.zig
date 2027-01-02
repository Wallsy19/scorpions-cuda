// MEM-CAP: PROM staging 1048576 bytes BSS; FWSEC DMA image 262144; sec2_bl 16384; scrubber bundle 65536
// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// tx_fwsec — FWSEC ignition: PROM parse, FRTS patch, GSP fire, WPR2 verify.
// Turing uses the WITH_LOADER path; GA10x/Ada use the HS portal path.
// scrubber_if_needed runs on non-Turing when BSI handoff is not DONE.

const std = @import("std");
const uefi = std.os.uefi;
const pci = @import("pci.zig");
const PciIo = @import("pci_io.zig").PciIo;
const console = @import("console.zig");
const files = @import("files.zig");
const family = @import("family.zig");
const tx_core = @import("tx_core.zig");
const manifest = @import("manifest.zig");
const tx_detach = @import("tx_detach.zig");

const TxError = tx_core.TxError;
const TxGpu = tx_core.TxGpu;

pub const Outcome = tx_detach.Outcome;

const PROM_WINDOW: u32 = 0x0030_0000;
const PROM_BYTES: usize = 1024 * 1024;
const FWSEC_IMAGE_CAP: usize = 256 * 1024;
const BL_CAP: usize = 16 * 1024;
const SCRUB_CAP: usize = 64 * 1024;
const BTL1_MAGIC: u32 = 0x314C_5442;
const SIG_SLOT: u32 = 384;

var rom_words: [PROM_BYTES / 4]u32 = undefined;
var bl_store: [BL_CAP]u8 = undefined;
var scrub_store: [SCRUB_CAP]u8 = undefined;
var scrub_image: [SCRUB_CAP]u8 = undefined;

pub const FwsecInfo = struct {
    image_off: u32,
    image_size: u32,
    stored_size: u32,
    imem_pa: u32,
    imem_va: u32,
    imem_size: u32,
    dmem_pa: u32,
    dmem_size: u32,
    data_off: u32,
    pkc_off: u32,
    engine_mask: u32,
    ucode_id: u32,
    sig_versions: u32,
    sig_off: u32,
    interface_off: u32,
    imem_sec_base: u32,
    imem_sec_size: u32,
};

pub const LayoutOut = struct {
    fb_size: u64,
    vga_base: u64,
    wpr_end: u64,
    frts_offset: u64,
    boot_offset: u64,
    gsp_offset: u64,
    heap_offset: u64,
    wpr_start: u64,
    nonwpr_start: u64,
};

const BooterHdr = struct {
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

fn logLine(text: []const u8) void {
    console.print("TX-FWSEC: ");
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

fn le16(d: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, @ptrCast(d[o..].ptr), .little);
}

fn le32(d: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, @ptrCast(d[o..].ptr), .little);
}

fn u16v(d: []const u8, o: usize) ?u16 {
    if (o + 2 > d.len) return null;
    return le16(d, o);
}

fn u32v(d: []const u8, o: usize) ?u32 {
    if (o + 4 > d.len) return null;
    return le32(d, o);
}

fn put32(d: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, @ptrCast(d[off..].ptr), v, .little);
}

fn isTuring(name: []const u8) bool {
    return family.isTuring(name);
}

fn asciiPath(out: *[80]u16, text: []const u8) ?[*:0]const u16 {
    if (text.len == 0 or text.len >= out.len) return null;
    for (text, 0..) |c, i| out[i] = c;
    out[text.len] = 0;
    return out[0..text.len :0];
}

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

pub fn bootFileSize(path: [*:0]const u16) ?u64 {
    const root = files.bootRoot() orelse return null;
    defer root.close() catch {};
    const f = root.open(path, .read, .{}) catch return null;
    defer f.close() catch {};
    var info_buf: [1024]u8 align(8) = undefined;
    const info = f.getInfo(.file, &info_buf) catch return null;
    if (info.file_size == 0) return null;
    return info.file_size;
}

fn familyAssetPath(wide: *[80]u16, prefix: []const u8, family_name: []const u8) ?[*:0]const u16 {
    var text: [64]u8 = undefined;
    const name = std.fmt.bufPrint(&text, "\\{s}{s}.bin", .{ prefix, family_name }) catch return null;
    return asciiPath(wide, name);
}

fn findBitHeader(rom: []const u8) ?usize {
    var a: usize = 0;
    while (a + 12 <= rom.len) {
        if (le16(rom, a) == 0xB8FF and std.mem.eql(u8, rom[a + 2 .. a + 6], "BIT\x00")) {
            const hs: usize = rom[a + 8];
            if (hs >= 12 and a + hs <= rom.len) {
                var sum: u32 = 0;
                for (rom[a .. a + hs]) |b| sum += b;
                if (sum & 0xFF == 0) return a;
            }
        }
        a += 2;
    }
    return null;
}

fn findExpansionOffset(rom: []const u8) ?usize {
    var curr: usize = 0;
    var base_size: ?usize = null;
    var n: usize = 0;
    while (n < 16) : (n += 1) {
        const pcir_off = curr + 0x18;
        const pcir = u16v(rom, pcir_off) orelse return null;
        const p = curr + pcir;
        if (p + 4 > rom.len) return null;
        const tag = rom[p .. p + 4];
        if (!(std.mem.eql(u8, tag, "PCIR") or std.mem.eql(u8, tag, "NPDS") or std.mem.eql(u8, tag, "RGIS"))) {
            return null;
        }
        const slen: usize = u16v(rom, p + 0x0a) orelse return null;
        const imglen: usize = u16v(rom, p + 0x10) orelse return null;
        if (p + 0x14 >= rom.len) return null;
        const code = rom[p + 0x14];
        var sub = imglen;
        const npde_at = ((p + slen + 0xf) & ~@as(usize, 0xf));
        if (npde_at + 4 <= rom.len and std.mem.eql(u8, rom[npde_at .. npde_at + 4], "NPDE")) {
            const rev = u16v(rom, npde_at + 4) orelse return null;
            if (rev == 0x100 or rev == 0x101) {
                sub = u16v(rom, npde_at + 8) orelse return null;
            }
        }
        if (code == 0xE0) {
            const base = base_size orelse return null;
            if (curr < base) return null;
            return curr - base;
        }
        if (code == 0x00 and base_size == null) {
            base_size = sub * 512;
        }
        const step = sub * 512;
        if (sub == 0 or curr + step + 0x20 > rom.len) return null;
        curr += step;
    }
    return null;
}

pub fn prom_find_fwsec(rom: []const u8, debug: bool) ?FwsecInfo {
    return promFindUcode(rom, if (debug) 0x45 else 0x85);
}

fn promFindUcode(rom: []const u8, want_app: u8) ?FwsecInfo {
    const bit = findBitHeader(rom) orelse return null;
    const expansion = findExpansionOffset(rom) orelse return null;
    if (bit + 10 >= rom.len) return null;
    const hdr_size: usize = rom[bit + 8];
    const stride: usize = rom[bit + 9];
    const tokens: usize = rom[bit + 10];
    if (stride < 6 or stride > 8) return null;
    var t: usize = 0;
    while (t < tokens) : (t += 1) {
        const tok = bit + hdr_size + t * stride;
        if (tok + 2 > rom.len) return null;
        if (rom[tok] != 0x70 or rom[tok + 1] != 0x02) continue;
        const data_ptr: usize = if (stride >= 8)
            (u32v(rom, tok + 4) orelse return null)
        else
            (u16v(rom, tok + 4) orelse return null);
        const table_off = u32v(rom, data_ptr) orelse return null;
        const table = expansion + table_off;
        if (table >= rom.len or rom[table] != 1) continue;
        if (table + 3 >= rom.len) return null;
        const esz: usize = rom[table + 2];
        const count: usize = rom[table + 3];
        if (esz == 0 or count > 256) return null;
        var e: usize = 0;
        while (e < count) : (e += 1) {
            const at = table + 6 + e * esz;
            if (at >= rom.len) return null;
            if (rom[at] != want_app) continue;
            const desc_rel = u32v(rom, at + 2) orelse return null;
            const desc_off = expansion + desc_rel;
            const vdesc = u32v(rom, desc_off) orelse return null;
            const ver = (vdesc >> 8) & 0xFF;
            const size = vdesc >> 16;
            if (vdesc & (1 << 2) != 0) {
                logFmt("FWSEC-TRACE: app 0x{x:0>2} descriptor at 0x{x} is ENCRYPTED (vDesc bit2, ver {d}) - refusing: a ciphertext FWSEC cannot be analysed or ignited", .{ want_app, desc_off, ver });
                return null;
            }
            if (want_app != 0x85 and ver != 3) continue;
            if (ver == 2) {
                const size_us: usize = size;
                const desc_end = desc_off + size_us;
                if (size_us < 60 or desc_end > rom.len) return null;
                const stored = u32v(rom, desc_off + 4) orelse return null;
                const image_size = (stored + 255) & ~@as(u32, 255);
                const image_off: u32 = @intCast(desc_end);
                if (stored == 0 or image_size > 64 * 1024 * 1024 or desc_end + stored > rom.len) return null;
                const sec_base = u32v(rom, desc_off + 32) orelse return null;
                const sec_size = u32v(rom, desc_off + 36) orelse return null;
                const dmem_load = u32v(rom, desc_off + 48) orelse return null;
                const dmem_off_img = u32v(rom, desc_off + 52) orelse return null;
                const pkc_off = u32v(rom, desc_off + 8) orelse return null;
                const imem_load = u32v(rom, desc_off + 24) orelse return null;
                if (sec_base +% sec_size != imem_load or dmem_off_img +% dmem_load > image_size) return null;
                return .{
                    .image_off = image_off,
                    .image_size = image_size,
                    .stored_size = stored,
                    .imem_pa = le32(rom, desc_off + 20),
                    .imem_size = le32(rom, desc_off + 24),
                    .imem_va = le32(rom, desc_off + 28),
                    .dmem_pa = 0,
                    .dmem_size = dmem_load,
                    .data_off = dmem_off_img,
                    .pkc_off = pkc_off,
                    .engine_mask = 0x400,
                    .ucode_id = 9,
                    .sig_versions = 0,
                    .sig_off = @as(u32, @intCast(desc_off)) + 60,
                    .interface_off = le32(rom, desc_off + 16),
                    .imem_sec_base = sec_base,
                    .imem_sec_size = sec_size,
                };
            }
            const size_us: usize = size;
            const desc_end = desc_off + size_us;
            if (ver != 3 or size_us < 44 or desc_end > rom.len) return null;
            const imem_phys = u32v(rom, desc_off + 16) orelse return null;
            const imem_load = u32v(rom, desc_off + 20) orelse return null;
            const dmem_phys = u32v(rom, desc_off + 28) orelse return null;
            const dmem_load = u32v(rom, desc_off + 32) orelse return null;
            const stored = u32v(rom, desc_off + 4) orelse return null;
            const image_size = (stored + 255) & ~@as(u32, 255);
            const image_off: u32 = @intCast(desc_end);
            const pkc_off = u32v(rom, desc_off + 8) orelse return null;
            if (stored == 0 or image_size > 64 * 1024 * 1024 or desc_end + stored > rom.len or imem_load +% dmem_load > image_size or pkc_off +% 384 > dmem_load) {
                return null;
            }
            return .{
                .image_off = image_off,
                .image_size = image_size,
                .stored_size = stored,
                .imem_pa = imem_phys,
                .imem_size = imem_load,
                .imem_va = u32v(rom, desc_off + 24) orelse return null,
                .dmem_pa = dmem_phys,
                .dmem_size = dmem_load,
                .data_off = imem_load,
                .pkc_off = pkc_off,
                .engine_mask = u16v(rom, desc_off + 36) orelse return null,
                .ucode_id = rom[desc_off + 38],
                .sig_versions = u16v(rom, desc_off + 40) orelse return null,
                .sig_off = @intCast(desc_off + 44),
                .interface_off = u32v(rom, desc_off + 12) orelse return null,
                .imem_sec_base = 0,
                .imem_sec_size = 0,
            };
        }
    }
    return null;
}

pub fn fuse_version(raw: u32) u32 {
    var value = raw & 0xffff;
    if (value == 0) return 0;
    var index: u32 = 0;
    while (value > 1) {
        value >>= 1;
        index += 1;
    }
    return index + 1;
}

pub fn fwsec_sig_offset(versions: u32, fuse_ver: u32, sig_size: u32) TxError!u32 {
    if (fuse_ver >= 16 or versions > 0xffff) return TxError.EInval;
    if (versions & (@as(u32, 1) << @intCast(fuse_ver)) == 0) return TxError.ERange;
    const below = versions & ((@as(u32, 1) << @intCast(fuse_ver)) - 1);
    return @popCount(below) * sig_size;
}

pub fn fwsec_patch_frts(image: []u8, fw: *const FwsecInfo, frts_offset: u64) TxError!void {
    if (frts_offset == 0 or frts_offset & 0xfff != 0 or (frts_offset >> 12) > 0xffff_ffff) {
        return TxError.EInval;
    }
    const d0: usize = fw.data_off;
    const io: usize = fw.interface_off;
    const d0_end = d0 + fw.dmem_size;
    if (d0_end > image.len or io + 4 > fw.dmem_size) return TxError.EInval;
    const dmem = image[d0 .. d0 + fw.dmem_size];
    if (dmem[io] != 1 or dmem[io + 1] != 4 or dmem[io + 2] != 8) return TxError.EIO;
    const entries: usize = dmem[io + 3];
    var off = io + 4;
    if (entries < 2 or off + entries * 8 > dmem.len) return TxError.EInval;
    var mapper: ?usize = null;
    var i: usize = 0;
    while (i < entries) : (i += 1) {
        const dest: usize = le32(dmem, off + 4);
        if (le32(dmem, off) == 4) {
            if (mapper != null or dest + 64 > dmem.len) return TxError.EInval;
            if (le16(dmem, dest + 4) != 3 or le16(dmem, dest + 6) < 64) return TxError.EIO;
            mapper = dest;
        }
        off += 8;
    }
    const mapper_off = mapper orelse return TxError.EIO;
    const cmd_off: usize = le32(dmem, mapper_off + 8);
    const cmd_size: usize = le32(dmem, mapper_off + 12);
    if (cmd_size < 44 or cmd_off + cmd_size > dmem.len) return TxError.EInval;
    var cmd: [44]u8 = @splat(0);
    put32(&cmd, 0, 1);
    put32(&cmd, 4, 24);
    put32(&cmd, 20, 2);
    put32(&cmd, 24, 1);
    put32(&cmd, 28, 20);
    put32(&cmd, 32, @truncate(frts_offset >> 12));
    put32(&cmd, 36, 0x100);
    put32(&cmd, 40, 2);
    @memcpy(dmem[cmd_off .. cmd_off + 44], &cmd);
    put32(dmem, mapper_off + 44, 0x15);
    if (!ultrafast()) {
        logFmt("FWSEC mapper patched: frts=0x{x} cmd@0x{x}", .{ frts_offset, cmd_off });
    }
}

fn decodeTuringLocalMemoryRange(lmr: u32) ?struct { mib: u32, ecc: bool } {
    const mag = (lmr >> 4) & 0x3f;
    const scale = lmr & 0xf;
    const raw_bytes = @as(u64, mag) << @intCast(scale + 20);
    const ecc = lmr & (1 << 30) != 0;
    const bytes = if (ecc) raw_bytes / 16 * 15 else raw_bytes;
    const mib: u32 = @truncate(bytes >> 20);
    if (mib >= 256 and mib <= 64 * 1024) return .{ .mib = mib, .ecc = ecc };
    return null;
}

fn fbGbOverrideMib() ?u32 {
    var buf: [32]u8 = undefined;
    const raw = files.readBoot(files.utf16("\\tu10x-fb-gb.txt"), &buf) orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const gib = std.fmt.parseInt(u64, trimmed, 10) catch return null;
    if (gib < 1 or gib > 64) return null;
    return @intCast(gib * 1024);
}

fn smallWprEffective(turing: bool) bool {
    const big = files.existsOnBoot(files.utf16("\\tx-big-wpr.txt"));
    const small = files.existsOnBoot(files.utf16("\\tx-small-wpr.txt"));
    if (big) return false;
    if (small) return true;
    return turing;
}

pub fn probe_usable_fb_mib(gpu: TxGpu, family_name: []const u8) ?struct { mib: u32, source: []const u8 } {
    const fb_raw = gpu.read32Raw(0x0011_83a4);
    if (!tx_core.inaccessible(fb_raw) and fb_raw >= 256 and fb_raw <= (1 << 19)) {
        return .{ .mib = fb_raw, .source = "FB_SIZE_MIB" };
    }
    if (isTuring(family_name)) {
        const lmr = gpu.read32Raw(0x0010_0ce0);
        if (!tx_core.inaccessible(lmr)) {
            if (decodeTuringLocalMemoryRange(lmr)) |d| {
                return .{ .mib = d.mib, .source = "LOCAL_MEMORY_RANGE" };
            }
        }
    }
    if (fbGbOverrideMib()) |mib| return .{ .mib = mib, .source = "fb_gb" };
    return null;
}

pub fn layout_from_registers(gpu: TxGpu, family_name: []const u8, image_size: u64, boot_size: u64) TxError!LayoutOut {
    const fb_raw = gpu.read32Raw(0x0011_83a4);
    const vga_raw = gpu.read32Raw(0x0062_5f04);
    const plm_raw = gpu.read32Raw(0x001f_a7c8);
    const lo_raw = gpu.read32Raw(0x001f_a82c);
    const hi_raw = gpu.read32Raw(0x001f_a830);
    if (!ultrafast()) {
        logFmt("layout inputs: fb_mib=0x{x:0>8} vga=0x{x:0>8} mmu_plm=0x{x:0>8} mmu_lo=0x{x:0>8} mmu_hi=0x{x:0>8} image=0x{x} boot=0x{x}", .{
            fb_raw, vga_raw, plm_raw, lo_raw, hi_raw, image_size, boot_size,
        });
    }
    const fb_mib: u32 = if (tx_core.inaccessible(fb_raw)) blk: {
        if (!isTuring(family_name)) return TxError.EIO;
        const lmr = gpu.read32Raw(0x0010_0ce0);
        const decoded = if (tx_core.inaccessible(lmr)) null else decodeTuringLocalMemoryRange(lmr);
        if (decoded) |d| {
            if (!ultrafast()) {
                logFmt("layout: LOCAL_MEMORY_RANGE 0x{x:0>8} decoded usable FB = {d} MiB (ecc={any}) - driver source", .{ lmr, d.mib, d.ecc });
            }
            break :blk d.mib;
        }
        if (fbGbOverrideMib()) |mib| {
            logFmt("layout: \\tu10x-fb-gb.txt override: FB size = {d} GiB (register decode skipped: 0x{x:0>8})", .{ mib / 1024, lmr });
            break :blk mib;
        }
        const cfg0 = gpu.pci.cfgRead32(0) orelse 0;
        const dev: u16 = @truncate(cfg0 >> 16);
        logFmt("layout: FB_SIZE_MIB PLM-locked on Turing (0x{x:0>8}), LOCAL_MEMORY_RANGE 0x{x:0>8} undecodable on 10de:{x:0>4} - no driver-exact FB source; defaulting to 8192 MiB - write \\tu10x-fb-gb.txt (GiB) or extend the fallback with a measured card", .{ fb_raw, lmr, dev });
        break :blk 8192;
    } else fb_raw;
    if (tx_core.inaccessible(lo_raw) or tx_core.inaccessible(hi_raw)) return TxError.EIO;
    const plm_pair: struct { plm: u32, check: bool } = if (tx_core.inaccessible(plm_raw)) blk: {
        if (!isTuring(family_name)) return TxError.EIO;
        if (!ultrafast()) {
            logFmt("layout: MMU_PLM PLM-locked on Turing (0x{x:0>8}) - skipping the lock-bit sanity check (lo/hi window remains the layout input)", .{plm_raw});
        }
        break :blk .{ .plm = 0, .check = false };
    } else .{ .plm = plm_raw, .check = true };
    if (fb_mib == 0 or fb_mib == 0xffff_ffff or (plm_pair.check and plm_pair.plm & 1 == 0)) return TxError.ENodev;
    const vga: u32 = if (tx_core.inaccessible(vga_raw)) blk: {
        logFmt("layout: VGA workspace gated (0x{x:0>8}) - dGPU was not the console owner; using the FB-top fallback (bit3=0 path, same value as a healthy card)", .{vga_raw});
        break :blk 0;
    } else vga_raw;
    const usable_fb = @as(u64, fb_mib) << 20;
    if (usable_fb < 256 << 20) {
        logLine("layout rejected: usable FB below 256 MiB");
        return TxError.ERange;
    }
    var vga_base = usable_fb - (1 << 20);
    if (vga & (1 << 3) != 0) {
        vga_base = (@as(u64, vga >> 8)) << 16;
        if (vga_base < usable_fb - (1 << 20)) {
            vga_base = usable_fb - 0x20000;
        }
    }
    if (vga_base >= usable_fb) {
        logLine("layout rejected: VGA base at or above usable FB");
        return TxError.ERange;
    }
    const mmu_lock_low = (@as(u64, lo_raw >> 4)) << 12;
    const mmu_hi = (@as(u64, hi_raw >> 4)) << 12;
    const mmu_top = (mmu_hi +| 0xffff) & ~@as(u64, 0xffff);
    const mmu_lock_valid = mmu_hi >= mmu_lock_low and (mmu_top >> 20) == (usable_fb >> 20);
    if (!mmu_lock_valid and !ultrafast()) {
        logLine("layout mmu: lock ignored (high address is not the FB top)");
    }
    const reserved = if (mmu_lock_valid and mmu_lock_low < vga_base) mmu_lock_low else vga_base;
    const wpr_end = reserved & ~@as(u64, 128 * 1024 - 1);
    const frts = wpr_end - (1 << 20);
    const boot = (frts -% boot_size) & ~@as(u64, 4095);
    const gsp = (boot -% image_size) & ~@as(u64, 64 * 1024 - 1);
    const heap_pair: struct { req: u64, tag: []const u8 } = if (smallWprEffective(isTuring(family_name)))
        .{ .req = 0xF0000, .tag = "small-WPR 960 KiB (Turing default, Cyridd recipe)" }
    else
        .{ .req = 88 << 20, .tag = "driver-exact 88 MiB" };
    const heap_off = (gsp -% heap_pair.req) & ~@as(u64, 1024 * 1024 - 1);
    const wpr_start = heap_off -% (1 << 20);
    const nonwpr_start = wpr_start -% (1 << 20);
    if (!ultrafast()) {
        logFmt("layout heap: {s} request=0x{x} heap_off=0x{x} wpr_start=0x{x} nonwpr=0x{x} (ACR landing prior 0x1fdf97000)", .{
            heap_pair.tag, heap_pair.req, heap_off, wpr_start, nonwpr_start,
        });
    }
    if (nonwpr_start >= usable_fb or wpr_end > usable_fb or wpr_start >= wpr_end or gsp >= boot or boot >= frts or frts >= wpr_end or nonwpr_start < usable_fb - (256 << 20)) {
        logLine("layout rejected: reservation calculation");
        return TxError.ERange;
    }
    logFmt("layout: fb=0x{x} vga=0x{x} frts=0x{x} wpr=[0x{x},0x{x}]", .{ usable_fb, vga_base, frts, wpr_start, wpr_end });
    return .{
        .fb_size = usable_fb,
        .vga_base = vga_base,
        .wpr_end = wpr_end,
        .frts_offset = frts,
        .boot_offset = boot,
        .gsp_offset = gsp,
        .heap_offset = heap_off,
        .wpr_start = wpr_start,
        .nonwpr_start = nonwpr_start,
    };
}

fn dmaAlloc(io: *PciIo, len: usize) TxError!DmaBuf {
    if (len == 0 or len > FWSEC_IMAGE_CAP) return TxError.ENodev;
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
        if (!ultrafast()) {
            const band: []const u8 = if (device >= 0x1_0000_0000) "HIGH" else "LOW";
            logFmt("DMA alloc: {d} pages memtype={d} dev=0x{x} [{s}] (PciIo)", .{ pages, mt, device, band });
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

fn readProm(gpu: TxGpu, chunked: bool) TxError![]const u8 {
    const chunk_words = rom_words.len / 16;
    var i: usize = 0;
    if (chunked) {
        while (i < 16) : (i += 1) {
            const base = i * chunk_words;
            var w: usize = 0;
            while (w < chunk_words) : (w += 1) {
                rom_words[base + w] = gpu.read32Raw(PROM_WINDOW + @as(u32, @intCast((base + w) * 4)));
            }
            if ((i + 1) % 4 == 0 and !ultrafast()) {
                logFmt("FWSEC: PROM read {d}%", .{(i + 1) * 100 / 16});
            }
        }
    } else {
        var w: usize = 0;
        while (w < rom_words.len) : (w += 1) {
            rom_words[w] = gpu.read32Raw(PROM_WINDOW + @as(u32, @intCast(w * 4)));
        }
    }
    const rom: [*]const u8 = @ptrCast(&rom_words);
    return rom[0..PROM_BYTES];
}

fn falconReset(gpu: TxGpu, base: u32, falcon2: u32, switch_to_falcon: bool) TxError!void {
    if (!ultrafast()) {
        logFmt("Falcon reset begin: base=0x{x} switch_to_falcon={any}", .{ base, switch_to_falcon });
    }
    gpu.pollUs(base + 0xf4, 1 << 31, 1 << 31, 1000, false) catch |e| {
        if (e != TxError.ETimeoutTolerated) return e;
        if (!ultrafast()) logLine("Falcon pre-reset timeout tolerated per HW bug 3419321");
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
            if (!ultrafast()) {
                logFmt("Falcon reset: BCR before = 0x{x:0>8} (valid={d} core_select={d})", .{ bcr, bcr & 1, (bcr >> 4) & 1 });
            }
            const falcon_confirmed = (bcr & 1) != 0 and ((bcr >> 4) & 1) == 0;
            if (!falcon_confirmed) {
                gpu.write32(falcon2 + 0x668, 0);
                try gpu.pollUs(falcon2 + 0x668, 1, 1, 1_000_000, true);
                const bcr2 = try gpu.read32(falcon2 + 0x668);
                if (!ultrafast()) logFmt("Falcon reset: BCR after switch = 0x{x:0>8}", .{bcr2});
            }
        }
    }
    gpu.pollUs(base + 0x10c, 0x6, 0, 1_000, false) catch |e| {
        if (e != TxError.ETimeoutTolerated) return e;
        if (!ultrafast()) {
            logFmt("Falcon DMACTL scrub poll timed out (tolerated): base=0x{x} - continuing (the HWCFG2 wait governs GA10x)", .{base});
        }
    };
    const chip = try gpu.read32(0);
    gpu.write32(base + 0x84, chip);
    if (!ultrafast()) {
        logFmt("Falcon reset done: base=0x{x} hwcfg=0x{x} chip=0x{x}", .{ base, hwcfg, chip });
    }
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
    if (!ultrafast() or !ok) {
        logFmt("FALCON-UNBLOCK: FBIF_CTL=0x{x:0>8} TRANSCFG0=0x{x:0>8} DMACTL=0x{x:0>8} (want ctl bit7=1, trans&7=5, dmactl=0)", .{ ctl_rb, trans_rb, dmactl_rb });
    }
    if (!ok) return TxError.EIO;
}

fn falconAuthorityProbe(gpu: TxGpu, base: u32, name: []const u8) u32 {
    const offs = [_]struct { n: []const u8, off: u32 }{
        .{ .n = "CPUCTL", .off = 0x100 },
        .{ .n = "CPUCTL_ALIAS", .off = 0x130 },
        .{ .n = "DMACTL", .off = 0x10c },
        .{ .n = "BOOTVEC", .off = 0x104 },
        .{ .n = "EXCI", .off = 0x0d0 },
        .{ .n = "HWCFG", .off = 0x0f4 },
        .{ .n = "ENG_RESET", .off = 0x3c0 },
        .{ .n = "RESET_PLM?", .off = 0x3c4 },
    };
    for (offs) |item| {
        const v = gpu.read32Raw(base + item.off);
        const tag: []const u8 = if (v & 0xbadf_0000 == 0xbadf_0000) "[BADF]" else if (v == 0xffff_ffff) "[FFFF]" else "";
        logFmt("AUTH-POST {s} +0x{x:0>3} {s} = 0x{x:0>8}{s}", .{ name, item.off, item.n, v, tag });
    }
    const pre = gpu.read32Raw(base + 0x100);
    if (pre & 0xbadf_0000 == 0xbadf_0000) {
        logFmt("AUTH-POST {s}: CPUCTL unreadable, write probe skipped", .{name});
        return pre;
    }
    gpu.write32(base + 0x100, pre | 0x40);
    const stuck = gpu.read32Raw(base + 0x100);
    logFmt("AUTH-POST {s}: CPUCTL write-probe 0x{x:0>8} -> 0x{x:0>8} ({s})", .{
        name,
        pre,
        stuck,
        if (stuck & 0x40 != 0) "bit6 STUCK - writes work" else "bit6 dropped - write-protected",
    });
    if (stuck & 0x40 == 0) gpu.write32(base + 0x100, pre);
    return stuck;
}

fn flcnAddr(addr: u32) u32 {
    return addr & 0x00ff_fffc;
}

fn wordFrom(data: []const u8, b: usize) u32 {
    var tmp: [4]u8 = .{ 0, 0, 0, 0 };
    var k: usize = 0;
    while (k < 4) : (k += 1) {
        if (b + k < data.len) tmp[k] = data[b + k];
    }
    return le32(&tmp, 0);
}

fn portalLoadImem(gpu: TxGpu, base: u32, dest: u32, va: u32, data: []const u8, secure: bool) void {
    const sec: u32 = if (secure) 1 << 28 else 0;
    const blocks = (data.len + 255) / 256;
    var tag = va >> 8;
    var blk: usize = 0;
    while (blk < blocks) : (blk += 1) {
        const off = blk * 256;
        gpu.write32(base + 0x180, flcnAddr(dest + @as(u32, @intCast(off))) | (1 << 24) | sec);
        gpu.write32(base + 0x188, tag & 0xffff);
        tag += 1;
        var w: usize = 0;
        while (w < 64) : (w += 1) {
            gpu.write32(base + 0x184, wordFrom(data, off + w * 4));
        }
    }
    if (!ultrafast()) {
        logFmt("PORTAL: IMEM loaded - {d} blocks, {d} bytes, dest=0x{x} va=0x{x} secure={any}", .{ blocks, data.len, dest, va, secure });
    }
}

fn portalLoadDmem(gpu: TxGpu, base: u32, dest: u32, data: []const u8) void {
    gpu.write32(base + 0x1c0, flcnAddr(dest) | (1 << 24));
    var off: usize = 0;
    while (off < data.len) {
        gpu.write32(base + 0x1c4, wordFrom(data, off));
        off += 4;
    }
    if (!ultrafast()) {
        logFmt("PORTAL: DMEM loaded - {d} bytes at dest=0x{x}", .{ data.len, dest });
    }
}

fn portalReadDmem(gpu: TxGpu, base: u32, dest: u32, out: []u32) void {
    var i: usize = 0;
    while (i < out.len) : (i += 1) {
        gpu.write32(base + 0x1c0, flcnAddr(dest + @as(u32, @intCast(i * 4))) | (1 << 24));
        out[i] = gpu.read32Raw(base + 0x1c4);
    }
}

fn startCpu(gpu: TxGpu, base: u32) void {
    const cpuctl_pre = gpu.read32Raw(base + 0x100);
    if (cpuctl_pre & (1 << 6) != 0) {
        gpu.write32(base + 0x130, 1 << 1);
    } else {
        gpu.write32(base + 0x100, 1 << 1);
    }
}

pub fn fwsec_ignite(gpu: TxGpu, layout: *const LayoutOut) TxError!void {
    const GSP_BASE: u32 = 0x0011_0000;
    const GSP_FBIF: u32 = 0x0011_0600;
    const GSP_FALCON2: u32 = 0x0011_1000;
    // WPR2 cold precondition: re-firing FWSEC against an already-up WPR is
    // undefined. The Turing path checks this in stage() before dispatching
    // to fwsec_ignite_tu10x; this guards the GA10x/AD10x path.
    const wpr_hi_entry = try gpu.read32(0x001f_a828);
    if ((wpr_hi_entry >> 4) != 0) {
        logFmt("FWSEC: WPR2 already initialized (hi=0x{x}) - refusing", .{wpr_hi_entry});
        return TxError.EBusy;
    }
    if (!ultrafast()) logFmt("FWSEC: reading PROM at 0x{x}", .{PROM_WINDOW});
    const rom = try readProm(gpu, true);
    if (!ultrafast()) logFmt("FWSEC: PROM bytes={d} signature=0x{x:0>4}", .{ PROM_BYTES, le16(rom, 0) });
    const fw = prom_find_fwsec(rom, false) orelse {
        logLine("FWSEC-TRACE: PROM parse found no FWSEC_PROD V3");
        return TxError.ENodev;
    };
    if (fw.engine_mask != 0x400) {
        logFmt("FWSEC-TRACE: unsupported engine mask=0x{x}", .{fw.engine_mask});
        return TxError.ENodev;
    }
    if (!ultrafast()) {
        logFmt("FWSEC: imem=0x{x}/0x{x} dmem=0x{x}/0x{x} pkc=0x{x} sigs=0x{x} ucode={d}", .{
            fw.imem_pa, fw.imem_size, fw.dmem_pa, fw.dmem_size, fw.pkc_off, fw.sig_versions, fw.ucode_id,
        });
        logFmt("FWSEC: stored=0x{x} dma_image=0x{x} (256-rounded, tail zeroed) data_off=0x{x}", .{
            fw.stored_size, fw.image_size, fw.data_off,
        });
        logFmt("FWSEC-TRACE: alloc {d} bytes for FWSEC image", .{fw.image_size});
    }
    var dma = dmaAlloc(gpu.pci, fw.image_size) catch {
        logLine("FWSEC-TRACE: dma_alloc FAILED");
        return TxError.ENodev;
    };
    defer dma.release(gpu.pci);
    if (@as(usize, fw.image_off) + fw.stored_size > rom.len) {
        logFmt("FWSEC-TRACE: image window 0x{x}+0x{x} outside the staged ROM (0x{x})", .{ fw.image_off, fw.stored_size, rom.len });
        return TxError.ENodev;
    }
    const image = dma.bytes();
    @memset(image, 0);
    @memcpy(image[0..fw.stored_size], rom[fw.image_off .. fw.image_off + fw.stored_size]);
    try fwsec_patch_frts(image, &fw, layout.frts_offset);
    if (!ultrafast()) logFmt("FWSEC: image staged ({d} bytes, frts patched)", .{fw.image_size});
    if (fw.ucode_id == 0 or fw.ucode_id > 16) {
        logFmt("FWSEC: ucode_id {d} out of the fuse-table range - refusing", .{fw.ucode_id});
        return TxError.EInval;
    }
    const fuse_raw = try gpu.read32(0x0082_41c0 + (fw.ucode_id - 1) * 4);
    const version = fuse_version(fuse_raw);
    if (!ultrafast()) logFmt("FWSEC: fuse raw=0x{x} version={d}", .{ fuse_raw, version });
    const sig_at = try fwsec_sig_offset(fw.sig_versions, version, SIG_SLOT);
    const d0: usize = fw.data_off;
    const sig_rom = @as(usize, fw.sig_off) + sig_at + 384;
    const sig_dma = d0 + fw.pkc_off + 384;
    if (sig_rom > rom.len or fw.imem_size > fw.image_size or d0 + fw.dmem_size > fw.image_size or sig_dma > fw.image_size) {
        logFmt("FWSEC-TRACE: descriptor geometry outside staged buffers (sig_rom=0x{x} sig_dma=0x{x} image=0x{x}) - refusing", .{ sig_rom, sig_dma, fw.image_size });
        return TxError.EInval;
    }
    @memcpy(image[d0 + fw.pkc_off .. d0 + fw.pkc_off + 384], rom[fw.sig_off + sig_at .. fw.sig_off + sig_at + 384]);
    asm volatile ("mfence" ::: .{ .memory = true });
    const GSP_SEC: u32 = 1 << 28;
    if (!ultrafast()) logLine("FWSEC: GSP falcon reset begin");
    try falconReset(gpu, GSP_BASE, GSP_FALCON2, true);
    try falconDmaUnblock(gpu, GSP_BASE, GSP_FBIF);
    _ = falconAuthorityProbe(gpu, GSP_BASE, "GSP");
    if (!ultrafast()) logLine("FWSEC: GSP reset+unblock ok");
    const imem = image[0..fw.imem_size];
    {
        const blocks = (imem.len + 255) / 256;
        if (!ultrafast()) logFmt("FWSEC: IMEM portal begin ({d} blocks)", .{blocks});
        var tag = fw.imem_va >> 8;
        var blk: usize = 0;
        while (blk < blocks) : (blk += 1) {
            const off = blk * 256;
            gpu.write32(GSP_BASE + 0x180, ((fw.imem_pa + @as(u32, @intCast(off))) & 0x00ff_fffc) | GSP_SEC | (1 << 24));
            gpu.write32(GSP_BASE + 0x188, tag & 0xffff);
            tag += 1;
            var w: usize = 0;
            while (w < 64) : (w += 1) {
                gpu.write32(GSP_BASE + 0x184, wordFrom(imem, off + w * 4));
            }
        }
        if (!ultrafast()) logFmt("FWSEC: portal IMEM done ({d} blocks, {d} bytes, secure)", .{ blocks, imem.len });
    }
    const dmem = image[fw.data_off .. fw.data_off + fw.dmem_size];
    portalLoadDmem(gpu, GSP_BASE, fw.dmem_pa, dmem);
    if (!ultrafast()) {
        logFmt("FWSEC: DMEM portal done ({d} bytes)", .{dmem.len});
        logLine("FWSEC: PKC params + BOOTVEC writes begin");
    }
    gpu.write32(GSP_FALCON2 + 0x210, fw.pkc_off);
    gpu.write32(GSP_FALCON2 + 0x19c, fw.engine_mask);
    gpu.write32(GSP_FALCON2 + 0x198, fw.ucode_id & 0xff);
    gpu.write32(GSP_FALCON2 + 0x180, 1);
    gpu.write32(GSP_BASE + 0x104, fw.imem_va);
    startCpu(gpu, GSP_BASE);
    if (!ultrafast()) logLine("FWSEC: HALT wait begin (5s cap)");
    const halt = gpu.pollUs(GSP_BASE + 0x100, 1 << 4, 1 << 4, 5_000_000, true);
    const cpuctl = gpu.read32Raw(GSP_BASE + 0x100);
    const exci = gpu.read32Raw(GSP_BASE + 0x0d0);
    const mbox0 = gpu.read32Raw(GSP_BASE + 0x40);
    if (!ultrafast()) {
        logFmt("FWSEC: portal forensic CPUCTL=0x{x:0>8} MAILBOX0=0x{x:0>8} EXCI=0x{x:0>8}", .{ cpuctl, mbox0, exci });
    }
    const scratch = try gpu.read32(0x1400 + 0x0e * 4);
    logFmt("FWSEC: result scratch=0x{x} expected_hi16=0", .{scratch});
    const wpr_lo = gpu.read32Raw(0x001f_a824);
    const wpr_hi = gpu.read32Raw(0x001f_a828);
    if (!ultrafast()) {
        logFmt("FWSEC: WPR2 low=0x{x} high=0x{x} expected_page=0x{x} end=0x{x}", .{
            wpr_lo, wpr_hi, layout.frts_offset >> 12, layout.wpr_end,
        });
    }
    try halt;
    if (scratch >> 16 != 0) return TxError.EIO;
    if ((wpr_hi >> 4) == 0 or (wpr_hi >> 4) < (wpr_lo >> 4) or ((@as(u64, wpr_hi >> 4)) << 12) >= layout.wpr_end or @as(u64, wpr_lo >> 4) != layout.frts_offset >> 12) {
        return TxError.EIO;
    }
    logLine("FWSEC: WPR2 verified");
}

pub fn fwsec_aperture_dead_signature(gpu: TxGpu) bool {
    const GSP: u32 = 0x0011_0000;
    const lo = gpu.read32Raw(0x001f_a824);
    const hi = gpu.read32Raw(0x001f_a828);
    const cpuctl = gpu.read32Raw(GSP + 0x100);
    const exci = gpu.read32Raw(GSP + 0x0d0);
    return lo == 0x1fff_fe00 and hi == 0 and cpuctl == 0 and (exci & 0xffff) == 0x3ff;
}

fn bar1Write(io: *PciIo, offset: u64, buf: []const u8) bool {
    if (buf.len % 4 != 0) return false;
    var off: usize = 0;
    while (off < buf.len) : (off += 4) {
        const v = le32(buf, off);
        if (!io.barWrite32(1, offset + off, v)) return false;
    }
    return true;
}

pub fn fwsec_ignite_tu10x(gpu: TxGpu, layout: *const LayoutOut, bl: []const u8, force_vram: bool) TxError!void {
    const GSP: u32 = 0x0011_0000;
    const FALCON2: u32 = 0x0011_1000;
    const BL_START_TAG: u32 = 0xfd;
    const BL_CODE_SIZE: usize = 0x200;
    if (bl.len < BL_CODE_SIZE) {
        logFmt("FWSEC-TU10X: sec2 BL blob too small ({d} bytes)", .{bl.len});
        return TxError.EInval;
    }
    const bsi = gpu.read32Raw(0x0011_80fc);
    if (!ultrafast()) {
        logFmt("FWSEC-TU10X: BSI_SCRATCH15=0x{x:0>8} handoff={d} (DONE=3)", .{ bsi, (bsi >> 29) & 7 });
        logFmt("FWSEC-TU10X: reading PROM at 0x{x}", .{PROM_WINDOW});
    }
    const rom = try readProm(gpu, false);
    const fw = prom_find_fwsec(rom, false) orelse {
        logLine("FWSEC-TU10X: PROM parse found no FWSEC_PROD (V2/V3)");
        return TxError.ENodev;
    };
    if (fw.engine_mask != 0x400) {
        logFmt("FWSEC-TU10X: unsupported engine mask=0x{x}", .{fw.engine_mask});
        return TxError.ENodev;
    }
    if (fw.imem_sec_base == 0 or fw.imem_sec_size == 0 or fw.imem_sec_base +% fw.imem_sec_size != fw.imem_size) {
        logFmt("FWSEC-TU10X: unexpected V2 split (sec 0x{x}+0x{x} != imem 0x{x}) - NS+SEC load cannot proceed", .{
            fw.imem_sec_base, fw.imem_sec_size, fw.imem_size,
        });
        return TxError.EInval;
    }
    if (!ultrafast()) {
        logFmt("FWSEC-TU10X: imem ns 0..0x{x} + sec 0x{x}+0x{x} dmem 0x{x} @img 0x{x} iface@0x{x} stored=0x{x}", .{
            fw.imem_sec_base, fw.imem_sec_base, fw.imem_sec_size, fw.dmem_size, fw.data_off, fw.interface_off, fw.stored_size,
        });
    }
    if (@as(usize, fw.image_off) + fw.stored_size > rom.len or fw.image_size < 8 or fw.data_off + fw.dmem_size > fw.image_size) {
        logFmt("FWSEC-TU10X: image geometry outside the staged ROM (0x{x}+0x{x} outside 0x{x}; data_off=0x{x} dmem=0x{x} image=0x{x})", .{
            fw.image_off, fw.stored_size, rom.len, fw.data_off, fw.dmem_size, fw.image_size,
        });
        return TxError.ENodev;
    }
    var dma = dmaAlloc(gpu.pci, fw.image_size) catch return TxError.ENodev;
    defer dma.release(gpu.pci);
    if (!ultrafast()) {
        logFmt("FWSEC-TU10X: staging allocated in the LOW band by default (dev=0x{x}) - >=4GiB is unreachable on some platforms (issue #74)", .{dma.dev});
    }
    const image = dma.bytes();
    @memset(image, 0);
    @memcpy(image[0..fw.stored_size], rom[fw.image_off .. fw.image_off + fw.stored_size]);
    try fwsec_patch_frts(image, &fw, layout.frts_offset);
    asm volatile ("mfence" ::: .{ .memory = true });
    if (force_vram) {
        logLine("FWSEC-TU10X: VRAM staging (FWSEC-FALLBACK retry arm - sysmem aperture dead)");
    }
    const FWSEC_VRAM_OFF: u64 = 0x0100_0000;
    if (force_vram) {
        const wrote = bar1Write(gpu.pci, FWSEC_VRAM_OFF, image);
        const rb0 = gpu.pci.barRead32(1, FWSEC_VRAM_OFF) orelse 0xffff_ffff;
        const rb1 = gpu.pci.barRead32(1, FWSEC_VRAM_OFF + 4) orelse 0xffff_ffff;
        const want0 = le32(image, 0);
        const want1 = le32(image, 4);
        if (!wrote or rb0 != want0 or rb1 != want1) {
            logFmt("FWSEC-TU10X: VRAM staging FAILED (write {any} readback 0x{x:0>8}/0x{x:0>8} want 0x{x:0>8}/0x{x:0>8}) - aborting before any GSP interaction", .{
                wrote, rb0, rb1, want0, want1,
            });
            return TxError.EIO;
        }
        logFmt("FWSEC-TU10X: image staged in VRAM at FB 0x{x} ({d} bytes, readback ok) - BL will fetch via LOCAL_FB aperture", .{
            FWSEC_VRAM_OFF, fw.image_size,
        });
    }
    gpu.write32(GSP + 0x080, 0);
    try falconReset(gpu, GSP, FALCON2, false);
    const chip = try gpu.read32(0x0);
    gpu.write32(GSP + 0x084, chip);
    const rm_rb = gpu.read32Raw(GSP + 0x084);
    const cpuctl = gpu.read32Raw(GSP + 0x100);
    logFmt("FWSEC-TU10X: GSP reset done: rm=0x{x:0>8} cpuctl=0x{x:0>8} chip=0x{x:0>8}", .{ rm_rb, cpuctl, chip });
    if (cpuctl & 0xBADF_0000 != 0) {
        logLine("FWSEC-TU10X: GSP locked (BADF) after reset");
        return TxError.EIO;
    }
    const ctl = try gpu.read32(GSP + 0x624);
    gpu.write32(GSP + 0x624, ctl | (1 << 7));
    gpu.write32(GSP + 0x10C, 0);
    gpu.write32(GSP + 0x600, 0x15);
    if (force_vram) {
        gpu.write32(GSP + 0x610, (0x15 & ~@as(u32, 7)) | 4);
    } else {
        gpu.write32(GSP + 0x610, 0x15);
    }
    const t4 = try gpu.read32(GSP + 0x610);
    if (!ultrafast()) {
        logFmt("FWSEC-TU10X: FBIF trans4=0x{x:0>8} dmactl cleared (vram_staging={any})", .{ t4, force_vram });
    }
    var desc: [0x54]u8 = @splat(0);
    const code_dev: u64 = if (force_vram) FWSEC_VRAM_OFF else dma.dev;
    const data_phys: u64 = if (force_vram) FWSEC_VRAM_OFF + fw.data_off else dma.dev + fw.data_off;
    put32(&desc, 0x20, 4);
    put32(&desc, 0x24, @truncate(code_dev));
    put32(&desc, 0x28, @truncate(code_dev >> 32));
    put32(&desc, 0x2C, 0);
    put32(&desc, 0x30, fw.imem_sec_base);
    put32(&desc, 0x34, fw.imem_sec_base);
    put32(&desc, 0x38, fw.imem_sec_size);
    put32(&desc, 0x3C, 0);
    put32(&desc, 0x40, @truncate(data_phys));
    put32(&desc, 0x44, @truncate(data_phys >> 32));
    put32(&desc, 0x48, fw.dmem_size);
    portalLoadDmem(gpu, GSP, 0, &desc);
    const imem_blocks = (try gpu.read32(GSP + 0x108)) & 0x1ff;
    if (@as(usize, imem_blocks) * 256 < BL_CODE_SIZE) {
        logFmt("FWSEC-TU10X: IMEM too small for BL ({d} blocks)", .{imem_blocks});
        return TxError.EInval;
    }
    const bl_dst = (imem_blocks - @as(u32, BL_CODE_SIZE / 256)) << 8;
    const bl_vec = BL_START_TAG << 8;
    if (!ultrafast()) {
        logFmt("FWSEC-TU10X: BL at IMEM dst=0x{x} (hwcfg {d} blocks), BOOTVEC=0x{x}{s}", .{
            bl_dst,
            imem_blocks,
            bl_vec,
            if (bl_dst == bl_vec) "" else "  <== dst != 0xfd00 (BL link addr; a 256-block IMEM puts it at 0xfe00 - normal, seen on every TU106/TU102 success too)",
        });
    }
    portalLoadImem(gpu, GSP, bl_dst, bl_vec, bl[0..BL_CODE_SIZE], false);
    gpu.write32(GSP + 0x104, bl_vec);
    const cpuctl_pre = gpu.read32Raw(GSP + 0x100);
    startCpu(gpu, GSP);
    const cpuctl_post = gpu.read32Raw(GSP + 0x100);
    if (!ultrafast()) {
        logFmt("FWSEC-TU10X: STARTCPU post-START CPUCTL=0x{x:0>8} (pre=0x{x:0>8}; 0x0 = core launched, 0x10 = START did not stick)", .{ cpuctl_post, cpuctl_pre });
        logLine("FWSEC-TU10X: STARTCPU, polling WPR2 up (5s budget)...");
    }
    var up = false;
    var wpr_lo: u32 = 0;
    var wpr_hi: u32 = 0;
    var i: u32 = 0;
    while (i < 5000) : (i += 1) {
        wpr_lo = gpu.read32Raw(0x001f_a824);
        wpr_hi = gpu.read32Raw(0x001f_a828);
        if ((wpr_hi >> 4) != 0 and @as(u64, wpr_lo >> 4) == layout.frts_offset >> 12) {
            logFmt("FWSEC-TU10X: *** WPR2 UP lo=0x{x} hi=0x{x} after {d}ms ***", .{ wpr_lo, wpr_hi, i });
            up = true;
            break;
        }
        stallMs(1);
    }
    if (!up) {
        const cpuctl_f = gpu.read32Raw(GSP + 0x100);
        const exci = gpu.read32Raw(GSP + 0x0d0);
        const mbox0 = gpu.read32Raw(GSP + 0x40);
        const scratch = gpu.read32Raw(0x1400 + 0x0e * 4);
        logFmt("FWSEC-TU10X: WPR2 never came up - lo=0x{x} hi=0x{x} CPUCTL=0x{x:0>8} EXCI=0x{x:0>8} MAILBOX0=0x{x:0>8} scratch=0x{x:0>8}", .{
            wpr_lo, wpr_hi, cpuctl_f, exci, mbox0, scratch,
        });
        logLine("FWSEC-TU10X: known causes (issue #74 four-cell matrix): 1) BIOS VT-d/IOMMU ON - it kills staging DMA in BOTH bands, turn it OFF first (SVM/AMD-V and Intel VT-x verified harmless); 2) a bridge on the path without bus master (see the DMA-PATH lines); 3) band problems are unlikely here - FWSEC staging is already LOW by default");
        return TxError.EIO;
    }
    if (files.existsOnBoot(files.utf16("\\tx-no-gsp-halt-gate.txt"))) {
        logLine("FWSEC-TU10X: \\tx-no-gsp-halt-gate.txt present - legacy completion (WPR2 match only, no HALT wait, no result check)");
        if (force_vram) {
            gpu.write32(GSP + 0x610, 0x15);
            logLine("FWSEC-TU10X: TRANSCFG4 restored to 0x15 (sysmem) after VRAM-staged FWSEC");
        }
        logFmt("FWSEC-TU10X: WPR2 verified (FRTS at 0x{x}) [legacy gate]", .{layout.frts_offset});
        return;
    }
    const want_hi: u32 = @truncate((layout.frts_offset + 0xe_0000) >> 8);
    if (wpr_hi != want_hi) {
        logFmt("FWSEC-TU10X: GSP-HALT gate: WPR2 hi=0x{x} != exact FRTS window end 0x{x} (frts+0xe0000) - refusing (reference shape demands exact lo AND hi)", .{ wpr_hi, want_hi });
        return TxError.EIO;
    }
    const cpuctl0 = gpu.read32Raw(GSP + 0x100);
    var halted = cpuctl0 & 0x10 != 0;
    var waited: u32 = 0;
    while (!halted and waited < 10_000) {
        stallMs(1);
        waited += 1;
        halted = gpu.read32Raw(GSP + 0x100) & 0x10 != 0;
    }
    const mb0 = gpu.read32Raw(GSP + 0x40);
    const mb1 = gpu.read32Raw(GSP + 0x44);
    const scratch = gpu.read32Raw(0x1400 + 0x0e * 4);
    logFmt("FWSEC-TU10X: GSP-HALT gate: CPUCTL 0x{x:0>8} -> halted={any} after {d}ms (exact WPR2 lo=0x{x} hi=0x{x})", .{
        cpuctl0, halted, waited, wpr_lo, wpr_hi,
    });
    logFmt("FWSEC-TU10X: FWSEC result (kernel shape): MAILBOX0=0x{x:0>8} MAILBOX1=0x{x:0>8} scratch0e=0x{x:0>8} frts_err=0x{x:0>4}", .{
        mb0, mb1, scratch, scratch >> 16,
    });
    if (!halted) {
        logLine("FWSEC-TU10X: GSP did not HALT within 10s - refusing to fire the booter on a running FWSEC (reference shape)");
        return TxError.EIO;
    }
    if (scratch >> 16 != 0) {
        logFmt("FWSEC-TU10X: scratch0e FRTS_ERR_CODE=0x{x:0>4} nonzero - FWSEC itself reported an error (kernel: NV_ERR_GENERIC); refusing", .{scratch >> 16});
        return TxError.EIO;
    }
    if (force_vram) {
        gpu.write32(GSP + 0x610, 0x15);
        logLine("FWSEC-TU10X: TRANSCFG4 restored to 0x15 (sysmem) after VRAM-staged FWSEC");
    }
    logFmt("FWSEC-TU10X: WPR2 verified (FRTS at 0x{x}) [GSP-HALT gate]", .{layout.frts_offset});
}

fn perSignatureSize(num_sigs: u32, header_total: u32, trailer_total: u32) ?u32 {
    if (num_sigs == 0 or trailer_total == 0 or header_total != trailer_total or trailer_total % num_sigs != 0) return null;
    return trailer_total / num_sigs;
}

fn loadBooter(bundle: []const u8) TxError!struct { hdr: BooterHdr, image: []const u8, sigs: []const u8 } {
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
    if (image_size != 7424 or hdr.patch_loc != 0x1a00 or hdr.ucode_id != 0xd or hdr.engine_id != 1 or hdr.num_sigs != 2 or sig_total != 384 * 2 or bundle.len != 72 + image_size + sig_total) {
        logFmt("Booter: geometry mismatch for scrub (image {d} patch 0x{x} ucode 0x{x} sigs {d} total {d})", .{
            image_size, hdr.patch_loc, hdr.ucode_id, hdr.num_sigs, sig_total,
        });
        return TxError.EInval;
    }
    return .{
        .hdr = hdr,
        .image = bundle[72 .. 72 + image_size],
        .sigs = bundle[72 + image_size ..],
    };
}

fn booterPatchStock(image: []u8, hdr: *const BooterHdr, signatures: []const u8, fuse_ver: u32) TxError!void {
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

pub fn scrubber_if_needed(gpu: TxGpu) TxError!void {
    const SEC2_BASE: u32 = 0x0084_0000;
    const SEC2_FBIF: u32 = 0x0084_0600;
    const SEC2_FALCON2: u32 = 0x0084_1000;
    const bsi = gpu.read32Raw(0x0011_80fc);
    const handoff = (bsi >> 29) & 7;
    logFmt("SCRUB: BSI_SCRATCH15=0x{x:0>8} handoff={d} (DONE=3)", .{ bsi, handoff });
    if (handoff >= 3) {
        logLine("SCRUB: handoff already DONE - skipping");
        return;
    }
    const bundle_read = readBootAsset(files.utf16("\\scrubber_ad10x.bin"), &scrub_store);
    const bundle = switch (bundle_read) {
        .ok => |b| b,
        .absent => {
            logLine("SCRUB: \\scrubber_ad10x.bin missing on boot volume");
            return TxError.ENodev;
        },
        .failed => {
            logLine("SCRUB: \\scrubber_ad10x.bin is present but unreadable - refusing to fire a partial image");
            return TxError.ENodev;
        },
    };
    const loaded = try loadBooter(bundle);
    const hdr = loaded.hdr;
    logFmt("SCRUB: bundle ok - code 0x{x}+0x{x}@va0x{x} data 0x{x}+0x{x} patch 0x{x} ucode 0x{x}", .{
        hdr.app_code_off, hdr.app_code_size, hdr.app_code_off, hdr.data_off, hdr.data_size, hdr.patch_loc, hdr.ucode_id,
    });
    if (hdr.ucode_id == 0 or hdr.ucode_id > 16) {
        logFmt("SCRUB: ucode_id {d} out of the fuse-table range - refusing", .{hdr.ucode_id});
        return TxError.EInval;
    }
    const fuse_raw = try gpu.read32(0x0082_4140 + (hdr.ucode_id - 1) * 4);
    const version = fuse_version(fuse_raw);
    logFmt("SCRUB: fuse_raw=0x{x:0>8} version={d} sigs={d}", .{ fuse_raw, version, hdr.num_sigs });
    if (loaded.image.len > scrub_image.len) return TxError.EInval;
    @memcpy(scrub_image[0..loaded.image.len], loaded.image);
    const image = scrub_image[0..loaded.image.len];
    try booterPatchStock(image, &hdr, loaded.sigs, version);
    const sig_dmem = hdr.patch_loc - hdr.data_off;
    asm volatile ("mfence" ::: .{ .memory = true });
    try falconReset(gpu, SEC2_BASE, SEC2_FALCON2, true);
    try falconDmaUnblock(gpu, SEC2_BASE, SEC2_FBIF);
    portalLoadImem(gpu, SEC2_BASE, 0, hdr.app_code_off, image[hdr.app_code_off .. hdr.app_code_off + hdr.app_code_size], true);
    portalLoadDmem(gpu, SEC2_BASE, 0, image[hdr.data_off .. hdr.data_off + hdr.data_size]);
    gpu.write32(SEC2_FALCON2 + 0x210, sig_dmem);
    gpu.write32(SEC2_FALCON2 + 0x19c, hdr.engine_id);
    gpu.write32(SEC2_FALCON2 + 0x198, hdr.ucode_id & 0xff);
    gpu.write32(SEC2_FALCON2 + 0x180, 1);
    gpu.write32(SEC2_BASE + 0x104, hdr.app_code_off);
    const cpuctl = try gpu.read32(SEC2_BASE + 0x100);
    logFmt("SCRUB start: cpuctl=0x{x}", .{cpuctl});
    startCpu(gpu, SEC2_BASE);
    const halt = gpu.pollUs(SEC2_BASE + 0x100, 1 << 4, 1 << 4, 5_000_000, true);

    const cpuctl_now = gpu.read32Raw(SEC2_BASE + 0x100);
    const exci = gpu.read32Raw(SEC2_BASE + 0x0d0);
    const tracepc = gpu.read32Raw(SEC2_BASE + 0x14c);
    const imemc = gpu.read32Raw(SEC2_BASE + 0x180);
    const dmectl2 = gpu.read32Raw(SEC2_BASE + 0x10c);
    const mbox0 = gpu.read32Raw(SEC2_BASE + 0x40);
    logFmt("SCRUB forensic: CPUCTL=0x{x:0>8} MAILBOX0=0x{x:0>8} EXCI=0x{x:0>8} TRACEPC=0x{x:0>8} IMEMC0=0x{x:0>8} DMACTL=0x{x:0>8}", .{
        cpuctl_now, mbox0, exci, tracepc, imemc, dmectl2,
    });
    const io = sig_dmem;
    var dump: [32]u32 = undefined;
    portalReadDmem(gpu, SEC2_BASE, io, &dump);
    var nonzero: usize = 0;
    for (dump) |w| {
        if (w != 0) nonzero += 1;
    }
    logFmt("SCRUB forensic: SEC2 DMEM@0x{x} nonzero words = {d}/32; first 8:", .{ io, nonzero });
    var di: usize = 0;
    while (di < 8) : (di += 1) {
        logFmt("  DMEM[{d}] = 0x{x:0>8}", .{ di, dump[di] });
    }
    const top = hdr.data_size & ~@as(u32, 0x7f);
    const top_off = if (top >= 64) top - 64 else 0;
    var stack: [16]u32 = undefined;
    portalReadDmem(gpu, SEC2_BASE, top_off, &stack);
    var stack_nz: usize = 0;
    for (stack) |w| {
        if (w != 0) stack_nz += 1;
    }
    logFmt("SCRUB forensic: SEC2 DMEM top window @0x{x}: nonzero {d}/16", .{ top_off, stack_nz });
    di = 0;
    while (di < 16) : (di += 1) {
        if (stack[di] != 0) logFmt("  TOP[{d}] = 0x{x:0>8}", .{ di, stack[di] });
    }

    var handoff_now: u32 = 0;
    var p: usize = 0;
    while (p < 50) : (p += 1) {
        const b = gpu.read32Raw(0x0011_80fc);
        handoff_now = (b >> 29) & 7;
        if (handoff_now >= 3) break;
        stallMs(100);
    }
    try halt;
    if (handoff_now < 3) {
        logFmt("SCRUB: SEC2 fired but handoff stuck at {d}", .{handoff_now});
        return TxError.ETimeout;
    }
    logLine("SCRUB: handoff DONE - SEC2/GSP domains un-gated");
}

pub fn stage(gpu: pci.Gpu, armed: bool, family_name: []const u8) Outcome {
    if (!armed) return .skipped;
    const tg = TxGpu.fromGpu(gpu);
    const turing = isTuring(family_name);

    if (turing) {
        if (!ultrafast()) {
            logFmt("TX-{s}: scrubber step skipped (not part of the proven Turing chain; BSI handoff state logged above)", .{family_name});
        }
    } else {
        scrubber_if_needed(tg) catch |e| {
            logFmt("scrubber_if_needed failed ({s})", .{@errorName(e)});
            return .failed;
        };
    }

    var wide_boot: [80]u16 = undefined;
    var wide_img: [80]u16 = undefined;
    const boot_path = familyAssetPath(&wide_boot, "gsp_boot_", family_name) orelse {
        logLine("gsp_boot path too long");
        return .failed;
    };
    const img_path = familyAssetPath(&wide_img, "fwimage_", family_name) orelse {
        logLine("fwimage path too long");
        return .failed;
    };
    const boot_size = bootFileSize(boot_path) orelse {
        logLine("gsp_boot asset missing or unreadable");
        return .failed;
    };
    const image_size = bootFileSize(img_path) orelse {
        logLine("fwimage asset missing or unreadable");
        return .failed;
    };

    const layout = layout_from_registers(tg, family_name, image_size, boot_size) catch |e| {
        logFmt("layout_from_registers failed ({s})", .{@errorName(e)});
        return .failed;
    };
    logFmt("layout ok (frts=0x{x})", .{layout.frts_offset});

    if (turing) {
        const wpr_hi = tg.read32(0x001f_a828) catch |e| {
            logFmt("WPR2_HI unreadable ({s})", .{@errorName(e)});
            return .failed;
        };
        const wpr_lo = tg.read32(0x001f_a824) catch |e| {
            logFmt("WPR2_LO unreadable ({s})", .{@errorName(e)});
            return .failed;
        };
        if (wpr_hi >> 4 != 0) {
            logFmt("TX-{s}: entry WPR2 lo=0x{x} hi=0x{x} (already up, POST/FLR provisioned) - FWSEC fire SKIPPED (cmp50hx mainline path) [fwsec=skipped]", .{
                family_name, wpr_lo, wpr_hi,
            });
            return .ran;
        }
        logFmt("TX-{s}: entry WPR2 lo=0x{x} hi=0x{x} (cold) - FWSEC will be fired by the loader [fwsec=ran]", .{
            family_name, wpr_lo, wpr_hi,
        });
        var wide_bl: [80]u16 = undefined;
        const bl_path = familyAssetPath(&wide_bl, "sec2_bl_", family_name) orelse {
            logLine("sec2_bl path too long");
            return .failed;
        };
        const bl = switch (readBootAsset(bl_path, &bl_store)) {
            .ok => |b| b,
            .absent, .failed => {
                logLine("Turing requires \\sec2_bl_<family>.bin (generic falcon BL) for the WITH_LOADER FWSEC fire");
                return .failed;
            },
        };
        fwsec_ignite_tu10x(tg, &layout, bl, false) catch |e| {
            if (fwsec_aperture_dead_signature(tg)) {
                logLine("FWSEC-FALLBACK: WPR2-never + empty-window + EXCI 0x3ff signature = the FBIF->sysmem aperture class (issues #89/#275) - VRAM-staged retry needs a function-level FLR this stage does not perform; failing closed");
            }
            logFmt("fwsec_ignite_tu10x failed ({s})", .{@errorName(e)});
            return .failed;
        };
    } else {
        fwsec_ignite(tg, &layout) catch |e| {
            logFmt("fwsec_ignite failed ({s})", .{@errorName(e)});
            return .failed;
        };
    }
    logLine("fwsec ok (WPR2 verified)");
    return .ran;
}
