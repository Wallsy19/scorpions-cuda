// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// tensor_profile — parse \arm-m2-tensor.txt and report the M2-tensor gate.
//
// The marker is operator-owned ASCII. Presence arms the post-booter host
// selector apply; the first non-comment token picks the profile. Absent
// returns .skip so the caller can leave the signed payload's gaming
// selectors untouched.

const std = @import("std");
const files = @import("files.zig");
const console = @import("console.zig");

pub const Profile = enum { gaming, quadro, read_only, skip };

var marker_buf: [128]u8 = undefined;
var last_unrecognised: bool = false;

/// Parse \arm-m2-tensor.txt. Returns .skip when the marker file is absent,
/// so the caller can short-circuit without a further check.
pub fn parse(stick_path: [*:0]const u16) Profile {
    last_unrecognised = false;
    if (!files.existsOnBoot(stick_path)) return .skip;
    const data = files.readBoot(stick_path, &marker_buf) orelse {
        console.printLine("TENSOR: arm-m2-tensor.txt present but unreadable - holding M2-tensor");
        return .read_only;
    };
    var it = std.mem.splitAny(u8, data, "\r\n");
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t");
        if (line.len == 0 or line[0] == '#') continue;
        const tok = firstToken(line);
        if (eqlIgnoreCase(tok, "gaming")) return .gaming;
        if (eqlIgnoreCase(tok, "quadro")) return .quadro;
        if (eqlIgnoreCase(tok, "read-only") or eqlIgnoreCase(tok, "report-only")) return .read_only;
        last_unrecognised = true;
        logUnrecognised(tok);
        return .read_only;
    }
    // Empty file or only-comments: default-safe gaming profile (payload already
    // wrote those values; host apply is a no-op).
    return .gaming;
}

/// One-line state report for the M2-tensor gate. Safe to call when the
/// marker is absent; prints the "absent" line in that case.
pub fn report(profile: Profile) void {
    switch (profile) {
        .skip => console.printLine("SAFETY: arm-m2-tensor.txt absent - M2-tensor host apply will be skipped"),
        .gaming => console.printLine("SAFETY: arm-m2-tensor.txt present - profile gaming"),
        .quadro => console.printLine("SAFETY: arm-m2-tensor.txt present - profile quadro"),
        .read_only => {
            if (last_unrecognised) {
                console.printLine("SAFETY: arm-m2-tensor.txt present - profile unrecognised");
            } else {
                console.printLine("SAFETY: arm-m2-tensor.txt present - profile read-only");
            }
        },
    }
}

/// Name of the profile for log lines (e.g. "gaming", "quadro").
pub fn name(profile: Profile) []const u8 {
    return switch (profile) {
        .gaming => "gaming",
        .quadro => "quadro",
        .read_only => "read-only",
        .skip => "skip",
    };
}

fn firstToken(line: []const u8) []const u8 {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    const start = i;
    while (i < line.len and line[i] != ' ' and line[i] != '\t') : (i += 1) {}
    return line[start..i];
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (asciiLower(x) != asciiLower(y)) return false;
    }
    return true;
}

fn asciiLower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

fn logUnrecognised(tok: []const u8) void {
    const n = @min(tok.len, 16);
    var buf: [96]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "TENSOR: arm-m2-tensor.txt unrecognised profile '{s}' - holding M2-tensor", .{tok[0..n]}) catch "TENSOR: arm-m2-tensor.txt unrecognised profile - holding M2-tensor";
    console.printLine(line);
}
