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
    // utf8ToUtf16Le does not bound-check its destination. A UTF-8 byte never
    // yields more than one UTF-16 unit, so chunks of at most 239 bytes always
    // fit; each cut backs off to a UTF-8 character boundary.
    var rest = text;
    while (rest.len > 0) {
        var cut = @min(rest.len, buf.len - 1);
        while (cut < rest.len and cut > 0 and (rest[cut] & 0xc0) == 0x80) cut -= 1;
        if (cut == 0) return;
        const n = std.unicode.utf8ToUtf16Le(buf[0 .. buf.len - 1], rest[0..cut]) catch return;
        buf[n] = 0;
        _ = con.outputString(buf[0..n :0]) catch {};
        rest = rest[cut..];
    }
}

pub fn printLine(text: []const u8) void {
    print(text);
    print("\r\n");
}
