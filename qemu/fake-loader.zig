// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — test fixture, not part of the shipped loader.
//
// A stand-in OS loader for the QEMU smoke test. It is placed on the test ESP
// at a path chain.zig looks for (e.g. \EFI\Microsoft\Boot\bootmgfw.efi) so the
// chainload really exercises LoadImage + StartImage against a valid PE image
// instead of only proving that a file exists.

const std = @import("std");
const uefi = std.os.uefi;

fn say(text: []const u8) void {
    const con = uefi.system_table.con_out orelse return;
    var buf: [240]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(buf[0 .. buf.len - 1], text) catch return;
    buf[n] = 0;
    _ = con.outputString(buf[0..n :0]) catch {};
}

pub fn main() uefi.Status {
    say("\r\n");
    say("=== CHAIN TARGET REACHED ===\r\n");
    say("=== fake OS loader running, chainload works ===\r\n");
    // Hold briefly so the line is visible even on a fast console, then hand
    // control back so the harness sees the chain return cleanly.
    if (uefi.system_table.boot_services) |bs| bs.stall(2_000_000) catch {};
    say("=== fake OS loader returning .success ===\r\n");
    return .success;
}
