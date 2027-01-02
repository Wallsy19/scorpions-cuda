// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA - Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// mock_gpu - opt-in synthetic GPU for exercising the write-path on any PC.
//
// Presence of \mock-gpu.txt on the boot volume is the request. When loaded,
// `active` is the single source of truth every real-hardware access path reads
// before touching PCI. Reads of BAR0 come from a 16 MiB BSS scratch
// (`mock_bar0`); writes go to the same scratch (dry-run still wins at the
// write intercept). Polls short-circuit: the expected value is forced into
// the scratch slot and the call returns success with a `MOCK:` log line, so
// stages make progress through hardware-handshake gates without us modelling
// firmware behaviour.
//
// Mock mode is a TESTING layer, not a hardware mitigation. It catches
// orchestration bugs (bad poll budgets, wrong register math, family-branch
// mistakes) on a laptop or QEMU - one more shakedown pass before a dry-run on
// a real NVIDIA card. Every existing safety gate still applies: the mock
// card's VID:DID must pass the whitelist (or skip marker), BDF pin, chip-id,
// manifest, arm files, and countdown just like a real card.

const std = @import("std");
const uefi = std.os.uefi;
const files = @import("files.zig");
const console = @import("console.zig");
const reg = @import("reg.zig");
const PciIo = @import("pci_io.zig").PciIo;

pub const FakeFamily = enum { tu10x, tu11x, ga102, ad102 };

/// Single source of truth. Set by load(); read by every real-hardware path.
pub var active: bool = false;

/// Synthetic card identity. Defaults match a stock RTX 2060 (10de:1f82,
/// tu10x). load() may override from \mock-gpu.txt.
pub var fake_vid: u16 = 0x10de;
pub var fake_did: u16 = 0x1f82;
pub var fake_family: FakeFamily = .tu10x;

/// 16 MiB BAR0 scratch. All register reads and writes against the mock card
/// land here. Any u32 read of an offset never written returns 0.
/// NVIDIA BAR0 is 16 MiB and covers PROM (0x300000) plus 0x9a0148.
pub var mock_bar0: [16 * 1024 * 1024]u8 = @splat(0);

/// A PciIo instance that stands in for the mock card's protocol pointer.
/// The Zig wrappers (barRead32 / barWrite32 / cfgRead16 / cfgRead32 /
/// cfgWrite16 / cfgWrite32) short-circuit on `active` and never dereference
/// this; only the DMA function pointers (allocate_buffer / map / unmap /
/// free_buffer) called directly by tx_booter / tx_fwsec need stubs, and the
/// others are left undefined - if a new call path appears, that's a bug for
/// the mock to catch, not a silent hardware access.
pub var mock_pci_io: PciIo = undefined;

var loaded: bool = false;
var seeded: bool = false;

const DEFAULT_LINE = "10de:1f82:tu10x";
const PROM_WINDOW: u32 = 0x0030_0000;
const FALCON_CAPS_TU10X: u32 = 0x0000_8100; // IMEM 256 blocks, DMEM 64 blocks
const FUSE_BITMAP_V2: u32 = 0x0000_0002; // fuse_version -> 2

// ---------------------------------------------------------------------------
// Load from \mock-gpu.txt
// ---------------------------------------------------------------------------

/// True when \mock-gpu.txt exists on the boot volume. Content is still read;
/// a bogus file never silently disables mock mode.
/// Boot-volume I/O errors are treated as a mock request so a present but
/// unreadable marker cannot fall through to real PciIo discovery.
pub fn requested() bool {
    const path = files.utf16("\\mock-gpu.txt");
    const root = files.bootRoot() orelse return true;
    defer root.close() catch {};
    const file = root.open(path, .read, .{}) catch |err| return err != error.NotFound;
    file.close() catch {};
    return true;
}

/// Parse \mock-gpu.txt (if present) and set the configured fields. Idempotent:
/// a second call is a no-op so main.zig and tx.zig can both call defensively.
pub fn load() void {
    if (loaded) return;
    loaded = true;

    installStubPciIo();

    if (!requested()) {
        active = false;
        return;
    }

    active = true;

    var raw: [128]u8 = undefined;
    const data = files.readBoot(files.utf16("\\mock-gpu.txt"), &raw) orelse {
        // File present but unreadable: mock mode stays active with defaults
        // so a boot-time filesystem glitch never flips back to real hardware.
        console.printLine("MOCK: \\mock-gpu.txt present but unreadable - using defaults 10de:1f82:tu10x");
        logConfig();
        return;
    };

    // One ASCII line, trim to the first \r or \n.
    var line: []const u8 = data;
    for (data, 0..) |c, i| {
        if (c == '\r' or c == '\n') {
            line = data[0..i];
            break;
        }
    }
    line = std.mem.trim(u8, line, " \t");

    if (line.len == 0) {
        logConfig();
        return;
    }

    if (!parseLine(line)) {
        var buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "MOCK: \\mock-gpu.txt parse failed on '{s}' - using defaults", .{line}) catch "MOCK: \\mock-gpu.txt parse failed - using defaults";
        console.printLine(msg);
        // Reset to defaults so a partial parse never leaves half-applied state.
        fake_vid = 0x10de;
        fake_did = 0x1f82;
        fake_family = .tu10x;
    }
    logConfig();
}

fn logConfig() void {
    var buf: [96]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "MOCK: synthetic GPU {x:0>4}:{x:0>4} family {s}, no real card will be touched", .{
        fake_vid, fake_did, @tagName(fake_family),
    }) catch "MOCK: synthetic GPU configured";
    console.printLine(msg);
}

/// VVVV:DDDD[:family] where family is tu10x|tu11x|ga102|ad102.
fn parseLine(line: []const u8) bool {
    var i: usize = 0;
    const vid = scanHex4(line, &i) orelse return false;
    if (i >= line.len or line[i] != ':') return false;
    i += 1;
    const did = scanHex4(line, &i) orelse return false;
    fake_vid = vid;
    fake_did = did;

    if (i == line.len) {
        fake_family = .tu10x;
        return true;
    }
    if (line[i] != ':') return false;
    i += 1;
    const fam = line[i..];
    if (eql(fam, "tu10x")) {
        fake_family = .tu10x;
    } else if (eql(fam, "tu11x")) {
        fake_family = .tu11x;
    } else if (eql(fam, "ga102")) {
        fake_family = .ga102;
    } else if (eql(fam, "ad102")) {
        fake_family = .ad102;
    } else return false;
    return true;
}

fn eql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

fn scanHex4(s: []const u8, i: *usize) ?u16 {
    var v: u32 = 0;
    var n: usize = 0;
    while (i.* < s.len and n < 4) : (i.* += 1) {
        const c = s[i.*];
        const d: u32 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => break,
        };
        v = (v << 4) | d;
        n += 1;
    }
    if (n == 0) return null;
    return @intCast(v);
}

// ---------------------------------------------------------------------------
// Pre-seed plausible register values so stages don't bail at parse time
// ---------------------------------------------------------------------------

/// Architecture-field values for PMC_BOOT_0 (bits 31:20). Each matches the
/// token `safety.chipIdOk` accepts, so the chip-id gate opens on mock boots.
fn pmcBoot0() u32 {
    return switch (fake_family) {
        .tu10x => 0x16600000, // Turing TU10x
        .tu11x => 0x16600000, // Turing TU11x (chipIdOk token; 0x168 is not accepted)
        .ga102 => 0x17200000, // Ampere GA10x
        .ad102 => 0x19200000, // Ada AD10x
    };
}

/// FB size in MiB, picked large enough that FRTS/WPR2 layout math has room.
fn fbSizeMib() u32 {
    return switch (fake_family) {
        .tu10x, .tu11x => 6 * 1024, // 6 GiB (RTX 2060-class)
        .ga102 => 10 * 1024, // 10 GiB (RTX 3080-class)
        .ad102 => 12 * 1024, // 12 GiB (RTX 4070Ti-class)
    };
}

/// Pre-populate the registers the stages inspect before any write runs.
/// Idempotent so main.zig and tx.zig can both call defensively.
pub fn seedRegisters() void {
    if (!active or seeded) return;

    var ok = true;

    // PMC_BOOT_0 - chip-id. Picked to satisfy safety.chipIdOk's architecture
    // whitelist for the configured family.
    ok = writeMock32(reg.PMC_BOOT_0, pmcBoot0() | 0xa1) and ok;

    // FB_SIZE_MIB - plausible frame-buffer size so tx_fwsec's layout math
    // doesn't collapse to zero.
    ok = writeMock32(reg.FB_SIZE_MIB, fbSizeMib()) and ok;

    // MMU_PLM / LOCK - layout_from_registers requires MMU_PLM bit 0 and
    // lock lo/hi consistent with FB size. Encoding matches WPR2: raw = addr >> 8.
    const fb_bytes: u64 = @as(u64, fbSizeMib()) * 1024 * 1024;
    ok = writeMock32(reg.MMU_PLM, 0xffff_ff8f) and ok;
    ok = writeMock32(reg.MMU_LOCK_LO, @intCast((fb_bytes - (1 << 20)) >> 8)) and ok;
    ok = writeMock32(reg.MMU_LOCK_HI, @intCast(fb_bytes >> 8)) and ok;

    // WPR2 stays 0 on a cold mock. tx_fwsec treats WPR2_HI != 0 as already
    // provisioned and skips FWSEC; publishFwsecWpr2 raises lo/hi after GSP
    // STARTCPU so the bring-up path can be shaken down.

    // Fuse PLM - locked value matching a stock card (all source-enable bits
    // set, all source-disable bits cleared). Same shape upstream tx_booter
    // expects: level-3 read/write, violation-report enabled.
    ok = writeMock32(reg.FUSE_SS_PLM, 0x0007_0077) and ok;

    // CAPS +0x108 and fuse bitmaps: FWSEC/portal refuse a zero IMEM size,
    // and fuse_version(0) misses every signature slot above bit 0.
    ok = writeMock32(0x0011_0108, FALCON_CAPS_TU10X) and ok;
    ok = writeMock32(0x0084_0108, FALCON_CAPS_TU10X) and ok;
    ok = writeMock32(reg.FUSE_VER, FUSE_BITMAP_V2) and ok;
    ok = writeMock32(reg.FUSE_VER_DECODE, FUSE_BITMAP_V2) and ok;
    ok = writeMock32(reg.FUSE_VER + 8 * 4, FUSE_BITMAP_V2) and ok;
    ok = writeMock32(reg.FUSE_VER_DECODE + 8 * 4, FUSE_BITMAP_V2) and ok;

    // Turing FEAT / speed-select window, seeded from the real TU104 (10de:1e89)
    // cold-state read captured in the rebar-chain success log on 2027-01-01.
    // These let the tensor/selector stage react in sim as the actual card does
    // before it opens: PLM STOCK-LOCK (0xffffff8f), selectors at fuse default,
    // READOUT nonzero (throttled), SM issue-rate modifier live.
    if (fake_family == .tu10x or fake_family == .tu11x) {
        ok = writeMock32(reg.TU10X_FEAT_PLM, 0xffff_ff8f) and ok;
        ok = writeMock32(reg.TU10X_FEAT_SS0, 0x0000_4010) and ok;
        ok = writeMock32(reg.TU10X_FEAT_SS1, 0x0000_0000) and ok;
        ok = writeMock32(reg.TU10X_FEAT_READOUT, 0x0040_0080) and ok;
        ok = writeMock32(reg.SM_ISSUE_RATE_MODIFIER, 0xbadf_1201) and ok;

        // Broader cold-state clone from the same real log, so sample-stage
        // scenarios react like the actual card: GFW/GSP/SEC2 status and the
        // PGC6 boot scratch that the M1 SAMPLE dump reports, plus the XP3G
        // link-PLM window M1 reads at the end.
        ok = writeMock32(reg.VGA_WORKSPACE, 0x0000_0001) and ok;
        ok = writeMock32(reg.GFW_PLM, 0xffff_ff8f) and ok;
        ok = writeMock32(reg.GFW_SCRATCH, 0x0000_03ff) and ok;
        ok = writeMock32(reg.GSP_CPUCTL, 0x0000_0010) and ok;
        ok = writeMock32(reg.PGC6_BSI_SCRATCH15, 0x2020_01bf) and ok;
        ok = writeMock32(reg.WPR2_LO, 0x1fff_fe00) and ok;
        ok = writeMock32(reg.SEC2_CPUCTL, 0x0000_0010) and ok;
        ok = writeMock32(reg.FUSE_EN_SW_OVERRIDE, 0x0000_0000) and ok;
        ok = writeMock32(reg.FUSE_SS_DP, 0x0000_0000) and ok;
        ok = writeMock32(reg.XP3G_PLM0, 0xffff_ff8f) and ok;
        ok = writeMock32(reg.XP3G_OVR0, 0x0000_0000) and ok;
        ok = writeMock32(reg.XP3G_VAL0, 0x0000_0000) and ok;
        ok = seedProm() and ok;
    }

    if (!ok) {
        console.printLine("MOCK: seedRegisters store missed - BAR0 scratch does not cover seeded offsets");
        return;
    }
    seeded = true;
}

fn writeMock8(off: u32, value: u8) bool {
    const o: usize = @intCast(off);
    if (o >= mock_bar0.len) return false;
    mock_bar0[o] = value;
    return true;
}

fn writeMock16(off: u32, value: u16) bool {
    return writeMock8(off, @truncate(value)) and writeMock8(off + 1, @truncate(value >> 8));
}

fn writeMockBytes(off: u32, bytes: []const u8) bool {
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        if (!writeMock8(off + @as(u32, @intCast(i)), bytes[i])) return false;
    }
    return true;
}

fn writePcir(base: u32, code: u8) bool {
    var ok = writeMock16(base + 0x18, 0x1c);
    ok = writeMockBytes(base + 0x1c, "PCIR") and ok;
    ok = writeMock16(base + 0x1c + 0x0a, 0x18) and ok;
    ok = writeMock16(base + 0x1c + 0x10, 1) and ok;
    ok = writeMock8(base + 0x1c + 0x14, code) and ok;
    return ok;
}

/// Minimal Turing V2 PROM: expansion pair, BIT, app 0x85, parseable FWSEC.
fn seedProm() bool {
    const p = PROM_WINDOW;
    var ok = writeMock16(p + 0x000, 0xaa55);
    ok = writePcir(p + 0x000, 0x00) and ok;
    ok = writeMock16(p + 0x200, 0xaa55) and ok;
    ok = writePcir(p + 0x200, 0xe0) and ok;

    const bit = [_]u8{ 0xff, 0xb8, 'B', 'I', 'T', 0, 0, 0, 12, 6, 1, 0x57 };
    ok = writeMockBytes(p + 0x40, &bit) and ok;
    ok = writeMockBytes(p + 0x4c, &[_]u8{ 0x70, 0x02, 0x00, 0x00, 0x60, 0x00 }) and ok;
    ok = writeMock32(p + 0x60, 0x80) and ok;
    ok = writeMockBytes(p + 0x80, &[_]u8{ 1, 6, 6, 1, 0, 0, 0x85, 0 }) and ok;
    ok = writeMock32(p + 0x88, 0xa0) and ok;

    const d = p + 0xa0;
    ok = writeMock32(d + 0, 0x003c_0201) and ok; // V2, size 60, header bit
    ok = writeMock32(d + 4, 0x300) and ok;
    ok = writeMock32(d + 16, 0) and ok; // interface_off
    ok = writeMock32(d + 20, 0) and ok;
    ok = writeMock32(d + 24, 0x200) and ok; // imem_load
    ok = writeMock32(d + 28, 0) and ok;
    ok = writeMock32(d + 32, 0x100) and ok; // sec_base
    ok = writeMock32(d + 36, 0x100) and ok; // sec_size
    ok = writeMock32(d + 48, 0x100) and ok; // dmem_load
    ok = writeMock32(d + 52, 0x200) and ok; // dmem image off

    const dmem = p + 0xdc + 0x200;
    ok = writeMockBytes(dmem + 0, &[_]u8{ 1, 4, 8, 2 }) and ok;
    ok = writeMock32(dmem + 4, 1) and ok;
    ok = writeMock32(dmem + 8, 0) and ok;
    ok = writeMock32(dmem + 12, 4) and ok;
    ok = writeMock32(dmem + 16, 0x20) and ok;
    ok = writeMock16(dmem + 0x20 + 4, 3) and ok;
    ok = writeMock16(dmem + 0x20 + 6, 64) and ok;
    ok = writeMock32(dmem + 0x20 + 8, 0x80) and ok;
    ok = writeMock32(dmem + 0x20 + 12, 44) and ok;
    return ok;
}

fn writeMock32(off: u32, value: u32) bool {
    const o: usize = @intCast(off);
    if (o + 4 > mock_bar0.len) return false;
    std.mem.writeInt(u32, @ptrCast(mock_bar0[o..].ptr), value, .little);
    return true;
}

fn readMock32(off: u32) u32 {
    const o: usize = @intCast(off);
    if (o + 4 > mock_bar0.len) return 0;
    return std.mem.readInt(u32, @ptrCast(mock_bar0[o..].ptr), .little);
}

/// FRTS offset from the same FB/VGA/MMU inputs layout_from_registers uses.
/// Image and boot sizes do not affect frts; only wpr_end does.
fn layoutFrtsFromScratch() ?u64 {
    const fb_raw = readMock32(reg.FB_SIZE_MIB);
    if (fb_raw == 0 or fb_raw == 0xffff_ffff) return null;
    const usable_fb = @as(u64, fb_raw) << 20;
    if (usable_fb < 256 << 20) return null;
    const vga_raw = readMock32(reg.VGA_WORKSPACE);
    var vga_base = usable_fb - (1 << 20);
    if (vga_raw & (1 << 3) != 0) {
        vga_base = (@as(u64, vga_raw >> 8)) << 16;
        if (vga_base < usable_fb - (1 << 20)) {
            vga_base = usable_fb - 0x20000;
        }
    }
    if (vga_base >= usable_fb) return null;
    const lo_raw = readMock32(reg.MMU_LOCK_LO);
    const hi_raw = readMock32(reg.MMU_LOCK_HI);
    const mmu_lock_low = (@as(u64, lo_raw >> 4)) << 12;
    const mmu_hi = (@as(u64, hi_raw >> 4)) << 12;
    const mmu_top = (mmu_hi +| 0xffff) & ~@as(u64, 0xffff);
    const mmu_lock_valid = mmu_hi >= mmu_lock_low and (mmu_top >> 20) == (usable_fb >> 20);
    const reserved = if (mmu_lock_valid and mmu_lock_low < vga_base) mmu_lock_low else vga_base;
    const wpr_end = reserved & ~@as(u64, 128 * 1024 - 1);
    if (wpr_end < (1 << 20)) return null;
    return wpr_end - (1 << 20);
}

/// Mock FWSEC hook: publish WPR2 lo/hi that match layout.frts_offset.
/// Turing's exact hi gate is (frts + 0xe0000) >> 8; Ampere/Ada only require
/// the lo page to match and hi below wpr_end, which this window satisfies.
fn publishFwsecWpr2() void {
    const frts = layoutFrtsFromScratch() orelse return;
    const lo: u32 = @truncate(frts >> 8);
    const hi: u32 = @truncate((frts + 0xe_0000) >> 8);
    _ = writeMock32(reg.WPR2_LO, lo);
    _ = writeMock32(reg.WPR2_HI, hi);
    console.printLine("MOCK: FWSEC WPR2 published from layout.frts_offset (no hardware)");
}

fn publishHalt(cpuctl_off: u32) void {
    const cur = readMock32(cpuctl_off);
    _ = writeMock32(cpuctl_off, cur | 0x10);
    console.printLine("MOCK: STARTCPU handshake - HALT published (no hardware)");
}

fn maybePublishWpr2AfterFwsecStart(off: u64, value: u32) void {
    // STARTCPU is bit 1 at CPUCTL +0x100, or the alias path at +0x130.
    const gsp = off == 0x0011_0100 or off == 0x0011_0130;
    const sec2 = off == 0x0084_0100 or off == 0x0084_0130;
    if (!gsp and !sec2) return;
    if (value & (1 << 1) == 0) return;
    if (gsp) publishFwsecWpr2();
    publishHalt(if (gsp) 0x0011_0100 else 0x0084_0100);
}

/// Dry-run skipped the scratch store; still run the STARTCPU handshake so
/// Turing's raw WPR2/HALT waits can complete against the mock BAR.
pub fn noteDryRunBarWrite(off: u64, value: u32) void {
    maybePublishWpr2AfterFwsecStart(off, value);
}

// ---------------------------------------------------------------------------
// Access helpers used by the PciIo and TxGpu intercepts
// ---------------------------------------------------------------------------

pub fn barRead32(off: u64) u32 {
    // Compare in u64 BEFORE the cast: `off + 4` would wrap for off near u64
    // max, leaving the cast to index past the 16 MiB mock scratch.
    if (off > mock_bar0.len - 4) return 0;
    const o: usize = @intCast(off);
    return std.mem.readInt(u32, @ptrCast(mock_bar0[o..].ptr), .little);
}

pub fn barWrite32(off: u64, value: u32) void {
    if (off > mock_bar0.len - 4) return;
    const o: usize = @intCast(off);
    std.mem.writeInt(u32, @ptrCast(mock_bar0[o..].ptr), value, .little);
    logWrite(off, value);
    maybePublishWpr2AfterFwsecStart(off, value);
}

fn logWrite(off: u64, value: u32) void {
    var buf: [96]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "MOCK: wrote BAR0[0x{x}] = 0x{x:0>8}", .{ off, value }) catch "MOCK: wrote BAR0";
    console.printLine(msg);
}

/// Cheater-poll: if the current scratch value already satisfies the mask,
/// succeed. Otherwise WRITE the expected value in and succeed anyway. The
/// log line makes it impossible to confuse with real firmware progress.
pub fn pollForced(off: u32, mask: u32, expect: u32) void {
    const cur = barRead32(off);
    if ((cur & mask) == expect) return;
    const new_val = (cur & ~mask) | (expect & mask);
    _ = writeMock32(off, new_val);
    var buf: [128]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "MOCK: pollUs forced BAR0[0x{x}] mask 0x{x:0>8} expect 0x{x:0>8} (wrote expected, no hardware)", .{ off, mask, expect }) catch "MOCK: pollUs forced (no hardware)";
    console.printLine(msg);
}

pub fn cfgRead16(offset: u32) u16 {
    // Offset 0x00 = VID, 0x02 = DID; everything else reads as zero.
    return switch (offset) {
        0x00 => fake_vid,
        0x02 => fake_did,
        else => 0,
    };
}

pub fn cfgRead32(offset: u32) u32 {
    // Offset 0 = VID|DID<<16; class at 0x08 is PCI base class 0x03 (display)
    // with subclass/prog-if 0 so pci.isNvidiaDisplay returns true on the
    // synthetic card.
    return switch (offset) {
        0x00 => @as(u32, fake_vid) | (@as(u32, fake_did) << 16),
        0x08 => 0x0300_0000,
        else => 0,
    };
}

pub fn cfgWriteLog(offset: u32, value: u32, width_bits: u8) void {
    var buf: [96]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "MOCK: cfg[0x{x}] <- 0x{x} ({d}-bit, no hardware)", .{ offset, value, width_bits }) catch "MOCK: cfg write (no hardware)";
    console.printLine(msg);
}

// ---------------------------------------------------------------------------
// Report (one SAFETY line, printed first in safety.reportState)
// ---------------------------------------------------------------------------

pub fn report() void {
    if (!active) return;
    var buf: [128]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "SAFETY: mock-gpu.txt present - synthetic GPU {x:0>4}:{x:0>4} ({s}), no real card touched", .{
        fake_vid, fake_did, @tagName(fake_family),
    }) catch "SAFETY: mock-gpu.txt present - synthetic GPU, no real card touched";
    console.printLine(msg);
}

// ---------------------------------------------------------------------------
// Stub PciIo function pointers
//
// Only allocate_buffer / map / unmap / free_buffer are called directly via
// the function-pointer fields (by tx_booter / tx_fwsec dmaAlloc). Every
// other field is left undefined; if a new call path appears that bypasses
// the Zig wrappers, it'll crash loudly rather than silently poke hardware.
// ---------------------------------------------------------------------------

const Status = uefi.Status;

fn stubAllocateBuffer(
    _: *PciIo,
    _: u32,
    _: u32,
    pages: usize,
    host: *?*anyopaque,
    _: u64,
) callconv(uefi.cc) Status {
    const bs = uefi.system_table.boot_services orelse return .device_error;
    // Use the raw function pointer so we match the UEFI ABI exactly - the
    // Zig wrapper insists on a typed MemoryType enum we don't need here.
    var ptr: [*]align(4096) uefi.Page = undefined;
    const st = bs._allocatePages(.any, .loader_data, pages, &ptr);
    if (st != .success) return st;
    host.* = @ptrCast(ptr);
    return .success;
}

fn stubMap(
    _: *PciIo,
    _: u32,
    host: ?*anyopaque,
    _: *usize,
    device: *u64,
    mapping: *?*anyopaque,
) callconv(uefi.cc) Status {
    // Identity map: mock DMA addresses equal host addresses. Nothing reads
    // them against real hardware in mock mode.
    device.* = @intFromPtr(host);
    mapping.* = null;
    return .success;
}

fn stubUnmap(_: *PciIo, _: ?*anyopaque) callconv(uefi.cc) Status {
    return .success;
}

fn stubFreeBuffer(_: *PciIo, pages: usize, host: ?*anyopaque) callconv(uefi.cc) Status {
    const bs = uefi.system_table.boot_services orelse return .device_error;
    const p = host orelse return .success;
    const ptr: [*]align(4096) uefi.Page = @ptrCast(@alignCast(p));
    return bs._freePages(ptr, pages);
}

fn installStubPciIo() void {
    mock_pci_io.allocate_buffer = @ptrCast(&stubAllocateBuffer);
    mock_pci_io.map = @ptrCast(&stubMap);
    mock_pci_io.unmap = @ptrCast(&stubUnmap);
    mock_pci_io.free_buffer = @ptrCast(&stubFreeBuffer);
}
