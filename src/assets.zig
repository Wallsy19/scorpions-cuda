// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const std = @import("std");
const files = @import("files.zig");
const console = @import("console.zig");
const family = @import("family.zig");

const File = std.os.uefi.protocol.File;

// Per-family bundle files the loader opens unconditionally for every card
// (loader/src/main.rs, read_asset_fmt): booter_load_<F>.bin,
// gsp_boot_desc_<F>.bin, gsp_boot_<F>.bin, fwimage_<F>.bin,
// fwsignature_<F>.bin. <F> is the asset-family token (tu10x / tu11x / ga102 /
// ad102) - the same token family.of() derives from the PCI device id, so the
// names built here match what the original loader reads at boot.
const bundle = [_][]const u8{
    "booter_load_",
    "gsp_boot_desc_",
    "gsp_boot_",
    "fwimage_",
    "fwsignature_",
};

pub fn present(family_name: []const u8) bool {
    const root = files.bootRoot() orelse {
        console.printLine("ASSETS: boot volume is not readable");
        return false;
    };
    defer root.close() catch {};

    var missing = false;
    for (bundle) |prefix| {
        if (!hasFamilyFile(root, prefix, family_name, ".bin")) {
            missing = true;
        }
    }
    // Turing (tu10x / tu11x) also needs the generic falcon BL for the
    // WITH_LOADER FWSEC fire - loader opens sec2_bl_<F>.bin, Turing only.
    if (family.isTuring(family_name)) {
        if (!hasFamilyFile(root, "sec2_bl_", family_name, ".bin")) missing = true;
    }
    // Unlock payload. The loader accepts, in its own precedence order:
    //   \v67-<F>-four-plm.bin   per-family four-write default (every family)
    //   \v67-direct-ss.bin      TU10x-only SS override
    //   \v67-cmp40hx-gen3.bin   TU10x-only CMP 40HX six-write payload
    // direct-ss and cmp40hx-gen3 carry die-keyed TU10x material and the loader
    // refuses them on any other family, so they count as a payload here only
    // when the card is tu10x.
    if (!payloadPresent(root, family_name)) {
        console.print("ASSETS: missing unlock payload for ");
        console.printLine(family_name);
        missing = true;
    }
    // AD10x boards may also want \scrubber_ad10x.bin for the FWSEC scrub, but
    // the loader opens it only when the card demands it, so its absence is not
    // fatal here - just reported.
    if (std.mem.eql(u8, family_name, "ad102")) {
        if (files.existsOn(root, files.utf16("\\scrubber_ad10x.bin"))) {
            console.printLine("ASSETS: scrubber_ad10x.bin present (AD10x FWSEC scrub)");
        } else {
            console.printLine("ASSETS: note: scrubber_ad10x.bin absent (only some AD10x boards need it)");
        }
    }
    if (!missing) {
        console.print("ASSETS: family ");
        console.print(family_name);
        console.printLine(" files are on the boot volume");
    }
    return !missing;
}

fn payloadPresent(root: *File, family_name: []const u8) bool {
    // Per-family four-write default, built as \v67-<F>-four-plm.bin.
    if (hasExact(root, family_name, "v67-", "-four-plm.bin")) return true;
    // TU10x-only alternatives (fixed names, not family-interpolated).
    if (std.mem.eql(u8, family_name, "tu10x")) {
        if (files.existsOn(root, files.utf16("\\v67-direct-ss.bin"))) return true;
        if (files.existsOn(root, files.utf16("\\v67-cmp40hx-gen3.bin"))) return true;
    }
    return false;
}

fn hasFamilyFile(root: *File, prefix: []const u8, family_name: []const u8, suffix: []const u8) bool {
    var name: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&name, "\\{s}{s}{s}", .{ prefix, family_name, suffix }) catch return false;
    var wide: [65]u16 = undefined;
    const n = asciiToUtf16(&wide, text);
    if (files.existsOn(root, wide[0..n :0])) return true;
    console.print("ASSETS: missing ");
    console.printLine(text);
    return false;
}

fn hasExact(root: *File, family_name: []const u8, prefix: []const u8, suffix: []const u8) bool {
    var name: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&name, "\\{s}{s}{s}", .{ prefix, family_name, suffix }) catch return false;
    var wide: [65]u16 = undefined;
    const n = asciiToUtf16(&wide, text);
    return files.existsOn(root, wide[0..n :0]);
}

fn asciiToUtf16(out: *[65]u16, text: []const u8) usize {
    const n = @min(text.len, out.len - 1);
    for (text[0..n], 0..) |c, i| out[i] = c;
    out[n] = 0;
    return n;
}
