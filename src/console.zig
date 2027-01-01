
// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const std = @import("std");
const uefi = std.os.uefi;
const files = @import("files.zig");
const build_options = @import("build_options");

/// Rolling capture of every byte passed to `print`. BSS only; no allocator.
var log_buf: [65536]u8 = @splat(0);
var log_len: usize = 0;
var log_overflow: bool = false;
/// When false, `print` still writes the console but does not append to the
/// stick buffer. Used for the flush trailer so the save cannot recurse.
var log_capture: bool = true;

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

fn emit(text: []const u8) void {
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

pub fn print(text: []const u8) void {
    if (comptime build_options.sim) {
        @import("sim/console.zig").print(text);
        return;
    }
    if (log_capture) appendLog(text);
    emit(text);
}

pub fn printLine(text: []const u8) void {
    if (comptime build_options.sim) {
        @import("sim/console.zig").printLine(text);
        return;
    }
    print(text);
    print("\r\n");
}

/// Write the captured console log to `\scorpions-cuda.log` on the boot
/// volume, overwriting any prior run. Errors are swallowed: a failed save
/// must never crash the boot. On success, one trailer line is printed to
/// the console only (not mirrored into the buffer).
pub fn flushToStick() void {
    if (comptime build_options.sim) {
        @import("sim/console.zig").flushToStick();
        return;
    }
    var file: ?*uefi.protocol.File = null;
    if (!files.openOrCreateOnBoot(files.utf16("\\scorpions-cuda.log"), &file)) return;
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
