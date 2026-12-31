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
// before touching PCI. Reads of BAR0 come from a 1 MiB BSS scratch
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

/// 1 MiB BAR0 scratch. All register reads and writes against the mock card
/// land here. Any u32 read of an offset never written returns 0.
pub var mock_bar0: [1024 * 1024]u8 = @splat(0);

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

// ---------------------------------------------------------------------------
// Load from \mock-gpu.txt
// ---------------------------------------------------------------------------

/// True when \mock-gpu.txt exists on the boot volume. Content is still read;
/// a bogus file never silently disables mock mode.
pub fn requested() bool {
    return files.existsOnBoot(files.utf16("\\mock-gpu.txt"));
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
        .tu11x => 0x16800000, // Turing TU11x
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
    seeded = true;

    // PMC_BOOT_0 - chip-id. Picked to satisfy safety.chipIdOk's architecture
    // whitelist for the configured family.
    writeMock32(reg.PMC_BOOT_0, pmcBoot0() | 0xa1);

    // FB_SIZE_MIB - plausible frame-buffer size so tx_fwsec's layout math
    // doesn't collapse to zero.
    writeMock32(reg.FB_SIZE_MIB, fbSizeMib());

    // WPR2 bounds - a 2 MiB window near the top of FB. These values are
    // read back by tx_fwsec/tx_booter; the exact numbers don't matter beyond
    // "plausible, well above 0".
    const fb_bytes: u64 = @as(u64, fbSizeMib()) * 1024 * 1024;
    const wpr2_hi: u64 = fb_bytes - 0x1000;
    const wpr2_lo: u64 = wpr2_hi - (2 * 1024 * 1024);
    writeMock32(reg.WPR2_LO, @intCast(wpr2_lo >> 8 & 0xffff_ffff));
    writeMock32(reg.WPR2_HI, @intCast(wpr2_hi >> 8 & 0xffff_ffff));

    // Fuse PLM - locked value matching a stock card (all source-enable bits
    // set, all source-disable bits cleared). Same shape upstream tx_booter
    // expects: level-3 read/write, violation-report enabled.
    writeMock32(reg.FUSE_SS_PLM, 0x0007_0077);
}

fn writeMock32(off: u32, value: u32) void {
    const o: usize = @intCast(off);
    if (o + 4 > mock_bar0.len) return;
    std.mem.writeInt(u32, mock_bar0[o..][0..4], value, .little);
}

// ---------------------------------------------------------------------------
// Access helpers used by the PciIo and TxGpu intercepts
// ---------------------------------------------------------------------------

pub fn barRead32(off: u64) u32 {
    if (off + 4 > mock_bar0.len) return 0;
    const o: usize = @intCast(off);
    return std.mem.readInt(u32, mock_bar0[o..][0..4], .little);
}

pub fn barWrite32(off: u64, value: u32) void {
    if (off + 4 > mock_bar0.len) return;
    const o: usize = @intCast(off);
    std.mem.writeInt(u32, mock_bar0[o..][0..4], value, .little);
    logWrite(off, value);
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
    writeMock32(off, new_val);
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
