// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// tx_fwsec — third stage, between tx_detach and tx_portal.
//
// Log evidence (TX-LOG-TRACE.txt, module loader::tx_fwsec, 1334 log lines
// across the issue corpus). Pairs it follows and is followed by:
// tx_detach -> tx_fwsec n=16, tx_fwsec -> tx_portal n=17, and the direct
// tx_fwsec -> tx_booter n=3 on simpler flows. Reads the fwimage_<F>.bin
// and fwsignature_<F>.bin files the loader manifests at TX-ROOT-DIR, and
// (on Turing) uses the generic falcon BL sec2_bl_<F>.bin for the
// WITH_LOADER fire. Opens the SEC2/FWSEC engine; the real ingress sequence
// is not in the logs - only its position and the files it consumes.
//
// This port writes nothing. It only reports the stage was reached.

const pci = @import("pci.zig");
const console = @import("console.zig");
const tx_detach = @import("tx_detach.zig");

pub const Outcome = tx_detach.Outcome;

pub fn stage(gpu: pci.Gpu, family_name: []const u8) Outcome {
    _ = gpu;
    _ = family_name;
    console.printLine("TX-FWSEC: stage reached - port not implemented, no GPU writes");
    return .skipped;
}
