// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// dry_run — opt-in intercept of GPU writes.
//
// Presence of \dry-run.txt on the boot volume is the request. `active` is the
// single source of truth read by TxGpu (BAR0) and PciIo (BAR / config writes).
// Dry-run is a supplement to the arm file and the other safety gates, never a
// replacement: stages still run only when every existing gate opens.

const std = @import("std");
const files = @import("files.zig");
const console = @import("console.zig");

/// Single source of truth. Set by the orchestrator; read by every write path.
pub var active: bool = false;

var loaded: bool = false;

/// True when \dry-run.txt exists on the boot volume. Content is not read.
pub fn requested() bool {
    load();
    return active;
}

/// Resolve the marker once and store it in `active`. Idempotent so the
/// orchestrator can call it defensively alongside the other supplement loads.
pub fn load() void {
    if (loaded) return;
    loaded = true;
    const path = files.utf16("\\dry-run.txt");
    const root = files.bootRoot() orelse {
        active = true;
        return;
    };
    defer root.close() catch {};
    const file = root.open(path, .read, .{}) catch |err| {
        active = err != error.NotFound;
        return;
    };
    file.close() catch {};
    active = true;
}

/// One-line status for the orchestrator. Print before the safety-gate lines
/// when dry-run is requested. The live tree logs through console, not a
/// separate Logger type.
pub fn report() void {
    console.printLine("SAFETY: dry-run.txt present - writes will be logged only, no GPU state will change");
}

fn printFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt, args) catch {
        console.printLine("DRY: log line truncated");
        return;
    };
    console.printLine(line);
}

pub fn logBarWrite(bar: u8, offset: u64, value: u32) void {
    printFmt("DRY: would write BAR{d}[0x{x}] = 0x{x}", .{ bar, offset, value });
}

pub fn logCfgWrite(offset: u32, value: u32) void {
    printFmt("DRY: would write cfg[0x{x}] = 0x{x}", .{ offset, value });
}

pub fn logPoll(offset: u32, expected: u32) void {
    printFmt("DRY: poll BAR0[0x{x}] expected 0x{x} (short-circuited)", .{ offset, expected });
}

pub fn logAttributes(op: []const u8, mask: u64) void {
    printFmt("DRY: would set PciIo attributes {s} mask 0x{x}", .{ op, mask });
}
