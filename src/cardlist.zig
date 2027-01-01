// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// cardlist — operator opt-in of PCI vendor:device IDs.
//
// `\tx-tested-cards.txt` is parsed once at start-up into a fixed BSS table
// of at most 64 VID:DID pairs. Every later gate looks the discovered card
// up here. A missing list is fail-closed unless `\skip-tested-cards.txt`
// is present; a present list always wins over that opt-out so a damaged
// file cannot be skipped. Only the parsed hex IDs are stored or logged.

const std = @import("std");
const files = @import("files.zig");
const console = @import("console.zig");

pub const Verdict = enum { ok, fail, skip };

const MAX_ENTRIES: usize = 64;
const LIST_CAP: usize = 16 * 1024;

const Entry = struct {
    vid: u16,
    did: u16,
};

var entries: [MAX_ENTRIES]Entry = @splat(.{ .vid = 0, .did = 0 });
var entry_count: usize = 0;
var loaded: bool = false;
var list_present: bool = false;
var list_usable: bool = false;
var skip_marker: bool = false;
var overflow_logged: bool = false;
var list_raw: [LIST_CAP]u8 = @splat(0);

pub fn load(stick_path: [*:0]const u16) void {
    loaded = true;
    entry_count = 0;
    overflow_logged = false;
    list_usable = false;
    skip_marker = files.existsOnBoot(files.utf16("\\skip-tested-cards.txt"));
    list_present = probeListPresent(stick_path);

    if (!list_present) {
        if (skip_marker) {
            console.printLine("CARDLIST: WARNING - \\tx-tested-cards.txt absent and \\skip-tested-cards.txt present; card whitelist DISABLED");
        } else {
            console.printLine("CARDLIST: \\tx-tested-cards.txt absent and no \\skip-tested-cards.txt - write stages will be held");
        }
        return;
    }

    if (skip_marker) {
        console.printLine("CARDLIST: \\skip-tested-cards.txt present but \\tx-tested-cards.txt exists - whitelist still runs");
    }

    const data = files.readBootAll(stick_path, &list_raw) orelse {
        console.printLine("CARDLIST: \\tx-tested-cards.txt is present but unreadable or too large - whitelist will fail closed");
        return;
    };

    parseList(data);
    list_usable = true;
}

/// True unless the list is confirmed absent (`NotFound`). `bootRoot` failure
/// and every other open error count as present so a skip marker cannot
/// disable the whitelist while the list may still be on the stick.
fn probeListPresent(path: [*:0]const u16) bool {
    const root = files.bootRoot() orelse return true;
    defer root.close() catch {};
    const file = root.open(path, .read, .{}) catch |err| return err != error.NotFound;
    file.close() catch {};
    return true;
}

pub fn verify(vid: u16, did: u16) Verdict {
    if (!loaded) return .fail;
    if (!list_present) {
        if (skip_marker) return .skip;
        return .fail;
    }
    if (!list_usable) return .fail;
    if (lookup(vid, did)) return .ok;
    return .fail;
}

pub fn report(vid: u16, did: u16) void {
    if (!loaded) {
        console.printLine("SAFETY: tx-tested-cards.txt not loaded - held");
        return;
    }
    if (!list_present) {
        if (skip_marker) {
            console.printLine("SAFETY: tx-tested-cards.txt absent - skip-tested-cards.txt present, card whitelist disabled");
        } else {
            console.printLine("SAFETY: tx-tested-cards.txt absent - no opt-out marker, write stages will be held");
        }
        return;
    }
    if (!list_usable) {
        console.printLine("SAFETY: tx-tested-cards.txt present but unreadable - held");
        return;
    }
    if (lookup(vid, did)) {
        printCardLine("SAFETY: card {x:0>4}:{x:0>4} is on tx-tested-cards.txt", vid, did);
        return;
    }
    printCardLine("SAFETY: card {x:0>4}:{x:0>4} is NOT on tx-tested-cards.txt - held", vid, did);
}

fn parseList(data: []const u8) void {
    var start: usize = 0;
    var i: usize = 0;
    while (i <= data.len) : (i += 1) {
        if (i < data.len and data[i] != '\n') continue;
        var line = data[start..i];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        parseLine(line);
        start = i + 1;
    }
}

fn parseLine(line_raw: []const u8) void {
    if (!isAscii(line_raw)) {
        console.printLine("CARDLIST: malformed VID:DID line ignored");
        return;
    }
    const line = std.mem.trim(u8, line_raw, " \t");
    if (line.len == 0 or line[0] == '#') return;
    const parsed = parseVidDid(line) orelse {
        console.printLine("CARDLIST: malformed VID:DID line ignored");
        return;
    };
    if (lookup(parsed.vid, parsed.did)) return;
    if (entry_count >= MAX_ENTRIES) {
        if (!overflow_logged) {
            console.printLine("CARDLIST: entry table full; later entries ignored");
            overflow_logged = true;
        }
        return;
    }
    entries[entry_count] = .{ .vid = parsed.vid, .did = parsed.did };
    entry_count += 1;
}

fn parseVidDid(line: []const u8) ?Entry {
    // Exactly VVVV:DDDD, then optional whitespace and a trailing # comment.
    // Anything else is malformed. The raw line is never logged.
    if (line.len < 9) return null;
    const vid = parse4hex(line[0..4]) orelse return null;
    if (line[4] != ':') return null;
    const did = parse4hex(line[5..9]) orelse return null;
    const rest = line[9..];
    if (rest.len == 0) return .{ .vid = vid, .did = did };
    var i: usize = 0;
    while (i < rest.len and (rest[i] == ' ' or rest[i] == '\t')) : (i += 1) {}
    if (i == 0) return null;
    if (i == rest.len) return .{ .vid = vid, .did = did };
    if (rest[i] == '#') return .{ .vid = vid, .did = did };
    return null;
}

fn parse4hex(hex: []const u8) ?u16 {
    if (hex.len != 4) return null;
    var v: u16 = 0;
    for (hex) |c| {
        const n = hexNibble(c) orelse return null;
        v = (v << 4) | n;
    }
    return v;
}

fn hexNibble(c: u8) ?u16 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn lookup(vid: u16, did: u16) bool {
    var i: usize = 0;
    while (i < entry_count) : (i += 1) {
        if (entries[i].vid == vid and entries[i].did == did) return true;
    }
    return false;
}

fn isAscii(s: []const u8) bool {
    for (s) |c| {
        if (c > 127) return false;
    }
    return true;
}

fn printCardLine(comptime fmt: []const u8, vid: u16, did: u16) void {
    var buf: [96]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt, .{ vid, did }) catch {
        console.printLine("SAFETY: card whitelist state line truncated - held");
        return;
    };
    console.printLine(line);
}
