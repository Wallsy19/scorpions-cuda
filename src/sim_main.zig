// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// Native entry for the offline simulator. Not an EFI image.

const std = @import("std");
const scenarios = @import("sim/scenarios.zig");

var stdout_buf: [1024]u8 = undefined;
var stdout_writer: std.Io.File.Writer = undefined;
var stdout_writer_ready: bool = false;

pub fn main(init: std.process.Init) u8 {
    var it = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch {
        writeOut(init, "SIM EXIT: ASSERT-FAIL: could not parse argv\n");
        return 1;
    };
    defer it.deinit();
    _ = it.skip();
    const name_z = it.next() orelse {
        writeOut(init, "SIM EXIT: ASSERT-FAIL: missing scenario name\n");
        return 1;
    };
    const name = std.mem.sliceTo(name_z, 0);

    const report = scenarios.run(name) catch |err| {
        var buf: [160]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "SIM EXIT: ASSERT-FAIL: scenario runner error {s}\n", .{@errorName(err)}) catch "SIM EXIT: ASSERT-FAIL: scenario runner error\n";
        writeOut(init, line);
        return 1;
    };

    printReport(init, report);
    return if (report.ok) 0 else 1;
}

fn printReport(init: std.process.Init, report: scenarios.Report) void {
    var buf: [512]u8 = undefined;
    writeOut(init, std.fmt.bufPrint(&buf, "SIM scenario: {s}\n", .{report.scenario}) catch "SIM scenario: ?\n");
    writeOut(init, std.fmt.bufPrint(&buf, "SIM stick: {d} files seeded\n", .{report.stick_files}) catch "SIM stick: ? files seeded\n");
    writeOut(init, std.fmt.bufPrint(&buf, "SIM gpu: {s} {s}\n", .{ report.gpu_id, report.gpu_family }) catch "SIM gpu: ?\n");
    writeOut(init, "SIM --- BEGIN CAPTURED LOG ---\n");
    writeOut(init, report.log);
    if (report.log.len == 0 or report.log[report.log.len - 1] != '\n') writeOut(init, "\n");
    writeOut(init, "SIM --- END CAPTURED LOG ---\n");
    writeOut(init, std.fmt.bufPrint(&buf, "SIM writes recorded: {d}\n", .{report.writes}) catch "SIM writes recorded: ?\n");
    writeOut(init, if (report.chain_reached) "SIM chain.startOs: reached\n" else "SIM chain.startOs: not reached\n");
    writeOut(init, std.fmt.bufPrint(&buf, "SIM chain attempts: {d}\n", .{report.chain_attempts}) catch "SIM chain attempts: ?\n");
    if (report.ok) {
        writeOut(init, "SIM EXIT: OK\n");
    } else {
        writeOut(init, std.fmt.bufPrint(&buf, "SIM EXIT: ASSERT-FAIL: {s}\n", .{report.fail_reason}) catch "SIM EXIT: ASSERT-FAIL: unknown\n");
    }
}

fn writeOut(init: std.process.Init, text: []const u8) void {
    if (!stdout_writer_ready) {
        stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &stdout_buf);
        stdout_writer_ready = true;
    }
    stdout_writer.interface.writeAll(text) catch {};
    stdout_writer.interface.flush() catch {};
}
