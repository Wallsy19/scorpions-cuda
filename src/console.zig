// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const std = @import("std");
const uefi = std.os.uefi;

pub fn print(text: []const u8) void {
    const con = uefi.system_table.con_out orelse return;
    var buf: [240]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(buf[0 .. buf.len - 1], text) catch return;
    buf[n] = 0;
    _ = con.outputString(buf[0..n :0]) catch {};
}

pub fn printLine(text: []const u8) void {
    print(text);
    print("\r\n");
}
