// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// manifest — SHA-256 verification of boot-volume asset files.
//
// `\manifest.sha256` is parsed once at start-up into a fixed BSS table.
// Every later asset load hashes the bytes that were actually read and
// looks the path up here. Missing manifest is fail-closed unless
// `\skip-manifest.txt` is present; a present manifest always wins over
// that opt-out so a damaged file cannot be skipped.

const std = @import("std");
const files = @import("files.zig");
const console = @import("console.zig");

pub const Verdict = enum { ok, fail, skip };

const MAX_ENTRIES: usize = 64;
const MAX_PATH: usize = 255;
const MANIFEST_CAP: usize = 64 * 1024;

const Entry = struct {
    hash: [32]u8,
    path: [MAX_PATH]u8,
    path_len: usize,
};

var entries: [MAX_ENTRIES]Entry = undefined;
var entry_count: usize = 0;
var loaded: bool = false;
var manifest_present: bool = false;
var manifest_usable: bool = false;
var skip_marker: bool = false;
var overflow_logged: bool = false;
var manifest_raw: [MANIFEST_CAP]u8 = undefined;

pub fn filePresent() bool {
    return manifest_present;
}

/// True only when the manifest file is absent AND `\skip-manifest.txt`
/// is present. A present manifest disables the opt-out.
pub fn optOutActive() bool {
    return loaded and !manifest_present and skip_marker;
}

pub fn entryCount() usize {
    return entry_count;
}

pub fn load(stick_path: [*:0]const u16) void {
    loaded = true;
    entry_count = 0;
    overflow_logged = false;
    manifest_usable = false;
    skip_marker = files.existsOnBoot(files.utf16("\\skip-manifest.txt"));
    manifest_present = probeManifestPresent(stick_path);

    if (!manifest_present) {
        if (skip_marker) {
            console.printLine("MANIFEST: WARNING - \\manifest.sha256 absent and \\skip-manifest.txt present; hash checks DISABLED");
        } else {
            console.printLine("MANIFEST: \\manifest.sha256 absent and no \\skip-manifest.txt - hash checks will hold every stage arm");
        }
        return;
    }

    if (skip_marker) {
        console.printLine("MANIFEST: \\skip-manifest.txt present but \\manifest.sha256 exists - hash checks still run");
    }

    const data = files.readBootAll(stick_path, &manifest_raw) orelse {
        console.printLine("MANIFEST: \\manifest.sha256 is present but unreadable or too large - hash checks will fail closed");
        return;
    };

    parseManifest(data);
    manifest_usable = true;
}

/// True unless the manifest is confirmed absent (`NotFound`). `bootRoot`
/// failure and every other open error count as present so a skip marker
/// cannot disable hash checks while the manifest may still be on the stick.
fn probeManifestPresent(path: [*:0]const u16) bool {
    const root = files.bootRoot() orelse return true;
    defer root.close() catch {};
    const file = root.open(path, .read, .{}) catch |err| return err != error.NotFound;
    file.close() catch {};
    return true;
}

pub fn report() void {
    if (!loaded) {
        console.printLine("MANIFEST: not loaded - hash checks will fail closed");
        return;
    }
    if (manifest_present) {
        var buf: [80]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "MANIFEST: {d} entries cached from \\manifest.sha256", .{entry_count}) catch "MANIFEST: entries cached from \\manifest.sha256";
        console.printLine(line);
        return;
    }
    if (skip_marker) {
        console.printLine("MANIFEST: hash checks disabled (\\skip-manifest.txt opt-out)");
        return;
    }
    console.printLine("MANIFEST: absent, hash checks required");
}

/// Verify a boot-volume file against the manifest by streaming its SHA-256
/// from disk — no full-file buffer required. Supersedes verifyBytes for real
/// asset checks; verifyBytes is kept for the opt-out probe in assets.zig.
pub fn verifyPath(path: [*:0]const u16) Verdict {
    if (!loaded) {
        console.printLine("MANIFEST: verify before load - fail closed");
        return .fail;
    }
    if (!manifest_present) {
        if (skip_marker) return .skip;
        logPath("MANIFEST: no manifest and no opt-out; refusing ", path);
        return .fail;
    }
    if (!manifest_usable) {
        logPath("MANIFEST: manifest unusable; refusing ", path);
        return .fail;
    }

    var ascii: [MAX_PATH]u8 = undefined;
    const raw_path = utf16ToAscii(path, &ascii) orelse {
        console.printLine("MANIFEST: asset path is not ASCII or is too long - fail closed");
        return .fail;
    };
    var norm: [MAX_PATH]u8 = undefined;
    const key = normalizePath(raw_path, &norm) orelse {
        logPath("MANIFEST: asset path must begin with / or \\; refusing ", path);
        return .fail;
    };

    const found = lookup(key) orelse {
        logAscii("MANIFEST: no manifest entry for ", key);
        return .fail;
    };
    const digest = files.sha256BootFile(path) orelse {
        logAscii("MANIFEST: could not read ", key);
        return .fail;
    };
    if (!std.mem.eql(u8, &found.hash, &digest)) {
        logAscii("MANIFEST: hash mismatch for ", key);
        logHash("MANIFEST: expected ", found.hash);
        logHash("MANIFEST: actual   ", digest);
        return .fail;
    }
    return .ok;
}

pub fn verifyBytes(path: [*:0]const u16, bytes: []const u8) Verdict {
    if (!loaded) {
        console.printLine("MANIFEST: verify before load - fail closed");
        return .fail;
    }
    if (!manifest_present) {
        if (skip_marker) return .skip;
        logPath("MANIFEST: no manifest and no opt-out; refusing ", path);
        return .fail;
    }
    if (!manifest_usable) {
        logPath("MANIFEST: manifest unusable; refusing ", path);
        return .fail;
    }

    var ascii: [MAX_PATH]u8 = undefined;
    const raw_path = utf16ToAscii(path, &ascii) orelse {
        console.printLine("MANIFEST: asset path is not ASCII or is too long - fail closed");
        return .fail;
    };
    var norm: [MAX_PATH]u8 = undefined;
    const key = normalizePath(raw_path, &norm) orelse {
        logPath("MANIFEST: asset path must begin with / or \\; refusing ", path);
        return .fail;
    };

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});

    const found = lookup(key) orelse {
        logAscii("MANIFEST: no manifest entry for ", key);
        return .fail;
    };
    if (!std.mem.eql(u8, &found.hash, &digest)) {
        logAscii("MANIFEST: hash mismatch for ", key);
        logHash("MANIFEST: expected ", found.hash);
        logHash("MANIFEST: actual   ", digest);
        return .fail;
    }
    return .ok;
}

fn parseManifest(data: []const u8) void {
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
    const line = std.mem.trim(u8, line_raw, " \t");
    if (line.len == 0 or line[0] == '#') return;
    if (line.len < 64 + 2 + 2) {
        console.printLine("MANIFEST: malformed line ignored");
        return;
    }
    var hash: [32]u8 = undefined;
    if (!parseHash(line[0..64], &hash)) {
        console.printLine("MANIFEST: malformed hash ignored");
        return;
    }
    if (line[64] != ' ' or line[65] != ' ') {
        console.printLine("MANIFEST: malformed separator ignored");
        return;
    }
    const path_raw = std.mem.trim(u8, line[66..], " \t");
    var norm: [MAX_PATH]u8 = undefined;
    const key = normalizePath(path_raw, &norm) orelse {
        console.printLine("MANIFEST: malformed path ignored");
        return;
    };
    if (lookup(key) != null) return;
    if (entry_count >= MAX_ENTRIES) {
        if (!overflow_logged) {
            console.printLine("MANIFEST: entry table full; later entries ignored");
            overflow_logged = true;
        }
        return;
    }
    entries[entry_count] = .{
        .hash = hash,
        .path = @splat(0),
        .path_len = key.len,
    };
    @memcpy(entries[entry_count].path[0..key.len], key);
    entry_count += 1;
}

fn lookup(key: []const u8) ?*const Entry {
    var i: usize = 0;
    while (i < entry_count) : (i += 1) {
        if (entries[i].path_len == key.len and std.mem.eql(u8, entries[i].path[0..key.len], key)) {
            return &entries[i];
        }
    }
    return null;
}

fn parseHash(hex: []const u8, out: *[32]u8) bool {
    if (hex.len != 64) return false;
    var i: usize = 0;
    while (i < 32) : (i += 1) {
        const hi = hexNibble(hex[i * 2]) orelse return false;
        const lo = hexNibble(hex[i * 2 + 1]) orelse return false;
        out[i] = (hi << 4) | lo;
    }
    return true;
}

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn utf16ToAscii(path: [*:0]const u16, out: *[MAX_PATH]u8) ?[]const u8 {
    var i: usize = 0;
    while (path[i] != 0) : (i += 1) {
        if (i >= MAX_PATH) return null;
        const c = path[i];
        if (c > 127) return null;
        out[i] = @intCast(c);
    }
    if (i == 0) return null;
    return out[0..i];
}

fn normalizePath(in: []const u8, out: *[MAX_PATH]u8) ?[]const u8 {
    if (in.len == 0 or in.len > MAX_PATH) return null;
    if (in[0] != '/' and in[0] != '\\') return null;
    var i: usize = 0;
    while (i < in.len) : (i += 1) {
        const c = in[i];
        if (c > 127) return null;
        out[i] = if (c == '\\') '/' else asciiLower(c);
    }
    return out[0..in.len];
}

fn asciiLower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

fn logPath(prefix: []const u8, path: [*:0]const u16) void {
    var ascii: [MAX_PATH]u8 = undefined;
    const text = utf16ToAscii(path, &ascii) orelse {
        console.print(prefix);
        console.printLine("(unprintable path)");
        return;
    };
    logAscii(prefix, text);
}

fn logAscii(prefix: []const u8, path: []const u8) void {
    console.print(prefix);
    console.printLine(path);
}

fn logHash(prefix: []const u8, hash: [32]u8) void {
    const hex = "0123456789abcdef";
    var out: [64]u8 = undefined;
    var i: usize = 0;
    while (i < 32) : (i += 1) {
        out[i * 2] = hex[hash[i] >> 4];
        out[i * 2 + 1] = hex[hash[i] & 0x0f];
    }
    console.print(prefix);
    console.printLine(out[0..]);
}
