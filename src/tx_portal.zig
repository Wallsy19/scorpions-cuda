// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// tx_portal — fourth stage, between tx_fwsec and tx_booter.
//
// Log evidence (TX-LOG-TRACE.txt, module loader::tx_portal, 185 log lines).
// Firing pair tx_fwsec -> tx_portal n=17 and tx_portal -> tx_booter n=17
// make this the predictable mid-point of the transaction. The name is
// upstream's own ("portal") - the logs give the position and the handoff,
// not the register sequence. Reasonable inference from upstream file layout
// (gsp_boot_<F>.bin and gsp_boot_desc_<F>.bin, loaded 24576/24576 and 76/76
// bytes respectively in the issue #362 trace) is that this is where the GSP
// boot descriptor is staged, but that is inference, not log fact.
//
// This port writes nothing. It only reports the stage was reached.

const pci = @import("pci.zig");
const console = @import("console.zig");
const tx_detach = @import("tx_detach.zig");

pub const Outcome = tx_detach.Outcome;

pub fn stage(gpu: pci.Gpu, family_name: []const u8) Outcome {
    _ = gpu;
    _ = family_name;
    console.printLine("TX-PORTAL: stage reached - port not implemented, no GPU writes");
    return .skipped;
}
