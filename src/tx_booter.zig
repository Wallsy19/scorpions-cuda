// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// tx_booter — fifth and final write stage, before control returns to tx and
// then the chainloader.
//
// Log evidence (TX-LOG-TRACE.txt, module loader::tx_booter, 1068 log lines).
// Firing pair tx_portal -> tx_booter n=17 and tx_booter -> gop_native n=12
// (also tx_booter -> tx n=7). Reads the booter_load_<F>.bin file the loader
// manifests at TX-ROOT-DIR (seen at 59224/59224 bytes for tu10x in issue
// #362). Fires the signed booter into the SEC2 engine that tx_fwsec and
// tx_portal have prepared, and arms the PLM payload (v67-<F>-four-plm.bin
// or the TU10x-only SS / cmp40hx variants). The register write sequence is
// not in the logs - only the position and the file it consumes.
//
// This port writes nothing. It only reports the stage was reached.

const pci = @import("pci.zig");
const console = @import("console.zig");
const tx_detach = @import("tx_detach.zig");

pub const Outcome = tx_detach.Outcome;

pub fn stage(gpu: pci.Gpu, family_name: []const u8) Outcome {
    _ = gpu;
    _ = family_name;
    console.printLine("TX-BOOTER: stage reached - port not implemented, no GPU writes");
    return .skipped;
}
