// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// M1: the read-only cold-state sample. Every register it reads, and every
// offset, is taken from upstream LOG LINES in TX-LOG-TRACE.txt, not from
// upstream source. The logs tag each read as [ok], [PRIV_VIOLATION] (value
// 0xbadf5040 - the card returns this on a locked read) or [NO_DECODE]
// (0xffffffff on a dead space). Other top-halfword 0xbadf values use the
// upstream buckets [UNDECODED] / [FLOORSWEPT] / [BADF_VARIANT].

const std = @import("std");
const pci = @import("pci.zig");
const reg = @import("reg.zig");
const console = @import("console.zig");

/// A labelled BAR0 read whose result is printed as the logs do it.
fn read(gpu: pci.Gpu, label: []const u8, offset: u32) void {
    const v = gpu.pci.barRead32(0, offset) orelse {
        var line: [96]u8 = undefined;
        if (std.fmt.bufPrint(&line, "SAMPLE {s} 0x{x:0>6} = [read failed]", .{ label, offset })) |t| {
            console.printLine(t);
        } else |_| {}
        return;
    };
    const tag = if (v == 0xffffffff)
        "[NO_DECODE]"
    else if (v == reg.PRIV_VIOLATION)
        "[PRIV_VIOLATION]"
    else if (v == 0xbadf1100)
        "[UNDECODED]"
    else if (v & 0xffffff00 == 0xbadf2000)
        "[FLOORSWEPT]"
    else if ((v >> 16) == 0xbadf)
        "[BADF_VARIANT]"
    else
        "[ok]";
    var line: [112]u8 = undefined;
    if (std.fmt.bufPrint(&line, "SAMPLE {s} 0x{x:0>6} = 0x{x:0>8} {s}", .{ label, offset, v, tag })) |t| {
        console.printLine(t);
    } else |_| {}
}

/// Result of the M1 sample. `boot0` is the PMC_BOOT_0 value the safety gate
/// uses for its chip-id sanity check; `null` means the read itself failed.
pub const Result = struct {
    boot0: ?u32,
};

pub fn readOnly(gpu: pci.Gpu) Result {
    console.printLine("TX: PHASE: SAMPLE (M1 read-only cold state)");

    // Chip-id is the one register read from BAR0:0 in the original sample().
    // The log line that labels it: SAMPLE PMC_BOOT_0 chip-id = 0x162000a1 [ok].
    const boot0 = gpu.pci.barRead32(0, reg.PMC_BOOT_0);
    read(gpu, "PMC_BOOT_0 chip-id", reg.PMC_BOOT_0);

    // Boot / identity cluster (all from log lines in issue #362 trace).
    read(gpu, "FB_SIZE_MIB        ", reg.FB_SIZE_MIB);
    read(gpu, "VGA_WORKSPACE      ", reg.VGA_WORKSPACE);
    read(gpu, "GFW_PLM            ", reg.GFW_PLM);
    read(gpu, "GFW_SCRATCH        ", reg.GFW_SCRATCH);
    read(gpu, "GSP_CPUCTL         ", reg.GSP_CPUCTL);
    read(gpu, "PGC6_BSI_SCRATCH15 ", reg.PGC6_BSI_SCRATCH15);

    // MMU / WPR2 (the window the transaction will use).
    read(gpu, "MMU_PLM            ", reg.MMU_PLM);
    read(gpu, "MMU_LOCK_LO        ", reg.MMU_LOCK_LO);
    read(gpu, "MMU_LOCK_HI        ", reg.MMU_LOCK_HI);
    read(gpu, "WPR2_LO            ", reg.WPR2_LO);
    read(gpu, "WPR2_HI            ", reg.WPR2_HI);

    // SEC2.
    read(gpu, "SEC2_CPUCTL        ", reg.SEC2_CPUCTL);

    // FUSE cluster.
    read(gpu, "FUSE_OPT_FEAT_OVR_D", reg.FUSE_OPT_FEAT_OVR_DISABLE);
    read(gpu, "FUSE_VER           ", reg.FUSE_VER);
    read(gpu, "FUSE_VER_DECODE    ", reg.FUSE_VER_DECODE);
    read(gpu, "FUSE_EN_SW_OVERRIDE", reg.FUSE_EN_SW_OVERRIDE);
    read(gpu, "FUSE_SS_PLM        ", reg.FUSE_SS_PLM);
    read(gpu, "SECURE_FEAT_OVR_QW ", reg.SECURE_FEAT_OVR_QUADRO_WR);
    read(gpu, "FUSE_SS_DP         ", reg.FUSE_SS_DP);
    read(gpu, "FUSE_SS_FFMA       ", reg.FUSE_SS_FFMA);
    read(gpu, "FUSE_SS_FMLA16     ", reg.FUSE_SS_FMLA16);
    read(gpu, "FUSE_SS_FMLA32     ", reg.FUSE_SS_FMLA32);
    read(gpu, "FUSE_SS_IMLA0      ", reg.FUSE_SS_IMLA0);
    read(gpu, "FUSE_SS_IMLA1      ", reg.FUSE_SS_IMLA1);
    read(gpu, "FUSE_SS_IMLA2      ", reg.FUSE_SS_IMLA2);
    read(gpu, "FUSE_SS_IMLA3      ", reg.FUSE_SS_IMLA3);
    read(gpu, "FUSE_SS_IMLA4      ", reg.FUSE_SS_IMLA4);

    // FEAT overrides.
    read(gpu, "FEAT_OVR_ECC       ", reg.FEAT_OVR_ECC);
    read(gpu, "FEAT_OVR_ECC_1     ", reg.FEAT_OVR_ECC_1);
    read(gpu, "FEAT_READOUT_0     ", reg.FEAT_READOUT_0);

    // SM.
    read(gpu, "SM_ISSUE_RATE_MOD  ", reg.SM_ISSUE_RATE_MODIFIER);

    // TU10x FEAT - our 2060 reports this cluster as [ok].
    read(gpu, "TU10x FEAT_PLM     ", reg.TU10X_FEAT_PLM);
    read(gpu, "TU10x FEAT_SS0     ", reg.TU10X_FEAT_SS0);
    read(gpu, "TU10x FEAT_READOUT ", reg.TU10X_FEAT_READOUT);

    // XP3G link-side PLMs.
    read(gpu, "XP3G PLM0          ", reg.XP3G_PLM0);
    read(gpu, "XP3G PLMC          ", reg.XP3G_PLMC);
    read(gpu, "XP3G OVR0          ", reg.XP3G_OVR0);
    read(gpu, "XP3G VAL0          ", reg.XP3G_VAL0);

    return .{ .boot0 = boot0 };
}
