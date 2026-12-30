// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// safety — guardrails checked before any write stage of the transaction.
//
// The write path is still stubbed, but these checks are wired in now so the
// safe-by-default posture holds the moment any stage gains a real write. They
// are deliberately read-only and cost nothing when disabled.
//
// Four gates, all independent:
//   1. ARM FILE   \i_know_what_i_am_doing.txt must exist, or every write
//                 stage is skipped. No "oops, I left the stick in" unlock.
//   2. BDF PIN    \tx-select-bdf.txt, if present, restricts the transaction
//                 to one PCI address. No "it tried my iGPU" accident.
//   3. CHIP-ID    PMC_BOOT_0 must be a plausible NVIDIA chip id. A card that
//                 replies 0xbadf5040 / 0xffffffff / 0x00000000 is in no
//                 state to receive writes and we refuse to attempt one.
//   4. COUNTDOWN  A 5-second any-key abort window right before any write
//                 stage, so the operator always has one last way out.

const std = @import("std");
const uefi = std.os.uefi;
const pci = @import("pci.zig");
const files = @import("files.zig");
const console = @import("console.zig");
const reg = @import("reg.zig");

// ---------------------------------------------------------------------------
// 1. Arm file
// ---------------------------------------------------------------------------

pub const Arm = enum { armed, disarmed };

/// Reads \i_know_what_i_am_doing.txt from the boot volume. The file's CONTENT
/// is not consulted: its presence alone is the arm. Absence is the default,
/// so a stick without the file never writes - "just plug it in" is safe.
pub fn armState() Arm {
    if (files.existsOnBoot(files.utf16("\\i_know_what_i_am_doing.txt"))) {
        return .armed;
    }
    return .disarmed;
}

// ---------------------------------------------------------------------------
// 2. BDF pin (which exact card)
// ---------------------------------------------------------------------------

pub const BdfPin = struct {
    seg: usize,
    bus: usize,
    dev: usize,
    fun: usize,
};

/// \tx-select-bdf.txt first non-empty, non-`#` line is "SSSS:BB:DD.F"
/// (segment:bus:dev.func, all hex). A missing or malformed file is null,
/// which means "no filter, act on every found card" - absence never widens
/// safety but also never strands a user who did not opt in.
pub fn bdfPin() ?BdfPin {
    var raw: [96]u8 = undefined;
    const data = files.readBoot(files.utf16("\\tx-select-bdf.txt"), &raw) orelse return null;
    var it = std.mem.splitAny(u8, data, "\r\n");
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t");
        if (line.len == 0 or line[0] == '#') continue;
        return parseBdf(line);
    }
    return null;
}

fn parseBdf(s: []const u8) ?BdfPin {
    // "SSSS:BB:DD.F"
    var i: usize = 0;
    const seg = scanHex(s, &i) orelse return null;
    if (i >= s.len or s[i] != ':') return null;
    i += 1;
    const bus = scanHex(s, &i) orelse return null;
    if (i >= s.len or s[i] != ':') return null;
    i += 1;
    const dev = scanHex(s, &i) orelse return null;
    if (i >= s.len or s[i] != '.') return null;
    i += 1;
    const fun = scanHex(s, &i) orelse return null;
    return .{ .seg = seg, .bus = bus, .dev = dev, .fun = fun };
}

fn scanHex(s: []const u8, i: *usize) ?usize {
    var v: usize = 0;
    var any = false;
    while (i.* < s.len) : (i.* += 1) {
        const c = s[i.*];
        const d: u8 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => break,
        };
        v = (v << 4) | d;
        any = true;
    }
    return if (any) v else null;
}

pub fn matchesBdf(gpu: pci.Gpu, pin: BdfPin) bool {
    return gpu.seg == pin.seg and gpu.bus == pin.bus and gpu.dev == pin.dev and gpu.fun == pin.fun;
}

// ---------------------------------------------------------------------------
// 3. Chip-id sanity on PMC_BOOT_0
// ---------------------------------------------------------------------------

/// A PMC_BOOT_0 value is plausible if the top-byte architecture nibble looks
/// like NVIDIA's 20-series era (0x16 TU10x, 0x19 GA10x, 0x1c AD10x) and the
/// lower bits are not the firmware "I refused that read" sentinels. The log
/// evidence for this is in TX-LOG-TRACE.txt: healthy cards report
/// `SAMPLE PMC_BOOT_0 chip-id = 0x162000a1 [ok]` (tu10x 2060) and similar.
pub fn chipIdOk(boot0: u32) bool {
    if (boot0 == 0 or boot0 == 0xffffffff or boot0 == reg.PRIV_VIOLATION) return false;
    const arch: u8 = @intCast((boot0 >> 20) & 0xff);
    // Known NVIDIA architecture nibbles seen across the log corpus: Turing
    // 0x162/0x164/0x166, Ampere 0x172/0x174, Ada 0x192/0x194.
    return arch == 0x162 or arch == 0x164 or arch == 0x166 or
        arch == 0x172 or arch == 0x174 or arch == 0x192 or arch == 0x194;
}

// ---------------------------------------------------------------------------
// 4. Countdown + any-key abort
// ---------------------------------------------------------------------------

/// Hold for `secs` seconds. Returns true if the operator pressed a key
/// (abort), false if the window elapsed (proceed). On firmware with no
/// console input the function is defensive: it returns true, so a missing
/// console never silently green-lights a write.
pub fn abortWindow(secs: usize) bool {
    const bs = uefi.system_table.boot_services orelse return true;
    const con = uefi.system_table.con_in orelse return true;
    con.reset(false) catch {};
    var ticks: usize = secs * 10;
    while (ticks > 0) : (ticks -= 1) {
        if (con.readKeyStroke()) |_| return true else |_| {}
        bs.stall(100_000) catch {};
    }
    return false;
}

// ---------------------------------------------------------------------------
// Composite: a single gate every write stage must pass through.
// ---------------------------------------------------------------------------

pub const Gate = enum { proceed, hold };

/// Combine every gate above into one decision. Prints exactly what it saw
/// so the log alone tells you why a transaction did or did not fire.
pub fn gateForWrite(gpu: pci.Gpu, boot0_sample: u32) Gate {
    // Arm file.
    if (armState() == .disarmed) {
        console.printLine("SAFETY: arm file \\i_know_what_i_am_doing.txt absent - no GPU writes");
        return .hold;
    }
    // BDF pin.
    if (bdfPin()) |pin| {
        if (!matchesBdf(gpu, pin)) {
            console.printLine("SAFETY: this card is not the BDF pinned in \\tx-select-bdf.txt - skipped");
            return .hold;
        }
        console.printLine("SAFETY: BDF pin matches this card");
    }
    // Chip-id sanity.
    if (!chipIdOk(boot0_sample)) {
        console.printLine("SAFETY: PMC_BOOT_0 does not look like a live NVIDIA chip id - no GPU writes");
        return .hold;
    }
    // Countdown.
    console.printLine("SAFETY: all gates open - write stage begins in 5 s, press any key to abort");
    if (abortWindow(5)) {
        console.printLine("SAFETY: operator pressed a key - aborting, no GPU writes");
        return .hold;
    }
    return .proceed;
}
