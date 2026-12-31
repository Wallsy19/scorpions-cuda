// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

// Why these ranges, and why the gaps - do not "tidy up" either.
//
// These ranges match upstream `asset_family` (loader/src/main.rs, byte for
// byte). They cover every device ID in the 217-card Compatible-GPUs table of
// the three transaction families (Turing, Ampere GA10x, Ada AD10x) and
// nothing else.
//
// The tu10x / tu11x split at 0x1f81 is NOT arbitrary round numbers. NVIDIA
// ships two distinct per-die BooterLoadUcode archives - TU102 for
// (TU102/104/106, the 20-series, Quadro RTX, CMP 40/50HX) and TU116 for
// (TU116/117, GTX 16 series, CMP 30HX). 0x1f81 is the first TU117 ID, so
// the 1exx span splits exactly there. Merging them routes TU116 cards
// through a TU102-signed booter.
//
// The GA10x range deliberately omits 0x2240..=0x22ff. Upstream verified
// (2026-11-02) that this block holds NO GPU cores - only GA104/GA106/GA107
// HD-audio functions (228b/228e/2291), Ada/Blackwell audio functions
// (22ba..be / 22e8..ec), Tegra/Orin/THOR/GB10 ARM blocks
// (2296..9e / 22ce..d1 / 22d8 / 22e6), and the GH100 H100 NVSwitch (22a3,
// Hopper). The class-03/function-0 enumeration filter already drops every
// one of these; the gap is defense-in-depth against a filter regression.
// Do not close it.
//
// Out of scope by design (no range entries, do not add any):
//   - 0x20b0 (GA100 A100), 0x20c2, 0x20f1 (A30). NOT GA10x; the arms
//     that previously routed these to ga102 were a cross-family hazard
//     and are deliberately removed.
//   - 0x23xx = Hopper.
//   - 0x2bxx+ = Blackwell (RTX 50 series). No upstream support.
//   - Pascal (GP10x, GTX 10 series) and Volta (GV100). Never supported
//     upstream.
pub fn of(device_id: u16) ?[]const u8 {
    if (device_id >= 0x2600 and device_id <= 0x28ff) return "ad102";
    if ((device_id >= 0x2200 and device_id <= 0x223f) or (device_id >= 0x2400 and device_id <= 0x25ff)) return "ga102";
    if (device_id >= 0x1e02 and device_id <= 0x1f80) return "tu10x";
    if ((device_id >= 0x1f81 and device_id <= 0x1fff) or (device_id >= 0x2182 and device_id <= 0x21d1)) return "tu11x";
    return null;
}

pub fn isTuring(name: []const u8) bool {
    return eql(name, "tu10x") or eql(name, "tu11x");
}

fn eql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x != y) return false;
    }
    return true;
}

test "family mapping matches the original device ranges" {
    const t = @import("std").testing;
    try t.expectEqualStrings("tu10x", of(0x1e04).?);
    try t.expectEqualStrings("tu11x", of(0x1f82).?);
    try t.expectEqualStrings("ga102", of(0x2204).?);
    try t.expectEqualStrings("ad102", of(0x2684).?);
    try t.expect(of(0x1180) == null);
}
