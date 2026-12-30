// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// tx_detach — second stage in the transaction, between `sample` and `tx_fwsec`.
//
// Log evidence (TX-LOG-TRACE.txt, upstream module loader::tx_detach, pair
// `tx -> tx_detach` is the most frequent "X then Y" pair in the trace with
// n=17; followed by `tx_detach -> tx_fwsec` at n=16). Purpose from the log
// chatter: quiesce the card so the SEC2 scrubber / FWSEC fire that follows
// runs against a cold, un-driven engine - the module is named "detach"
// because it severs anything firmware init has attached.
//
// This Zig port writes nothing. The real register sequence is not in the
// logs - only the module name and its position - so there is nothing to
// safely port yet. The function logs that the stage was entered and reports
// skipped so the orchestrator knows to abort.

const pci = @import("pci.zig");
const console = @import("console.zig");

pub const Outcome = enum { skipped, ran, failed };

pub fn stage(gpu: pci.Gpu) Outcome {
    _ = gpu;
    console.printLine("TX-DETACH: stage reached - port not implemented, no GPU writes");
    return .skipped;
}
