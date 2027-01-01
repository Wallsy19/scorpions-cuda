// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const files = @import("files.zig");

var log_buf: [65536]u8 = @splat(0);
var log_len: usize = 0;
var log_overflow: bool = false;
var log_capture: bool = true;

pub fn reset() void {
    log_len = 0;
    log_overflow = false;
    log_capture = true;
}

pub fn captured() []const u8 {
    return log_buf[0..log_len];
}

fn appendLog(text: []const u8) void {
    if (log_overflow) return;
    const space = log_buf.len - log_len;
    if (text.len <= space) {
        @memcpy(log_buf[log_len..][0..text.len], text);
        log_len += text.len;
        return;
    }
    if (space > 0) {
        @memcpy(log_buf[log_len..][0..space], text[0..space]);
        log_len = log_buf.len;
    }
    log_overflow = true;
}

pub fn print(text: []const u8) void {
    if (log_capture) appendLog(text);
}

pub fn printLine(text: []const u8) void {
    print(text);
    print("\r\n");
}

pub fn flushToStick() void {
    const path = utf16("\\scorpions-cuda.log");
    var file: ?*@import("std").os.uefi.protocol.File = null;
    if (!files.openOrCreateOnBoot(path, &file)) return;
    const f = file orelse return;
    defer f.close() catch {};
    if (!files.writeAll(f, log_buf[0..log_len])) return;
    if (log_overflow) {
        if (!files.writeAll(f, "LOG: buffer full, trailing output truncated\r\n")) return;
    }
    f.flush() catch return;

    log_capture = false;
    printLine("LOG: saved to \\scorpions-cuda.log");
    log_capture = true;
}

fn utf16(comptime ascii: []const u8) [*:0]const u16 {
    const wide = comptime blk: {
        var out: [ascii.len:0]u16 = undefined;
        for (ascii, 0..) |c, i| out[i] = c;
        break :blk out;
    };
    return &wide;
}
