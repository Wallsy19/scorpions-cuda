// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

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
