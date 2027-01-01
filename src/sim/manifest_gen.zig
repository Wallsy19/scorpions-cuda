// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const std = @import("std");

pub const Asset = struct {
    path: []const u8,
    bytes: []const u8,
};

/// Hash each asset with SHA-256 and write sha256sum text-mode lines into `out`.
/// Paths are emitted with a leading backslash to match `\manifest.sha256`.
pub fn writeManifest(out: []u8, assets: []const Asset) ?[]const u8 {
    var used: usize = 0;
    const hex = "0123456789abcdef";
    for (assets) |asset| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(asset.bytes, &digest, .{});
        if (used + 64 + 2 + asset.path.len + 1 > out.len) return null;
        var i: usize = 0;
        while (i < 32) : (i += 1) {
            out[used + i * 2] = hex[digest[i] >> 4];
            out[used + i * 2 + 1] = hex[digest[i] & 0x0f];
        }
        used += 64;
        out[used] = ' ';
        out[used + 1] = ' ';
        used += 2;
        @memcpy(out[used..][0..asset.path.len], asset.path);
        used += asset.path.len;
        out[used] = '\n';
        used += 1;
    }
    return out[0..used];
}
