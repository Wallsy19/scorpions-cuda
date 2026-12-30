// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// tx — the transaction orchestrator.
//
// Firing order is taken from upstream LOG LINES in TX-LOG-TRACE.txt, not from
// upstream source. The most-frequent "X -> Y" pairs in the trace are:
//
//   tx         -> tx_detach     n=17
//   tx_detach  -> tx_fwsec      n=16
//   tx_fwsec   -> tx_portal     n=17
//   tx_portal  -> tx_booter     n=17
//   tx_booter  -> (gop_native, chainload)
//
// So the sequence here is: sample (M1) -> tx_detach -> tx_fwsec -> tx_portal
// -> tx_booter. Each stage either runs, fails, or reports skipped; any
// outcome other than `ran` aborts the chain before the next write. This
// implements the fail-closed rule: a partial CUDA cores sequence is never
// run against a card.

const pci = @import("pci.zig");
const family = @import("family.zig");
const assets = @import("assets.zig");
const sample = @import("sample.zig");
const safety = @import("safety.zig");
const console = @import("console.zig");
const tx_detach = @import("tx_detach.zig");
const tx_fwsec = @import("tx_fwsec.zig");
const tx_portal = @import("tx_portal.zig");
const tx_booter = @import("tx_booter.zig");

pub fn run(gpus: []const pci.Gpu) usize {
    var completed: usize = 0;
    for (gpus) |gpu| {
        const name = family.of(gpu.device_id) orelse {
            console.printLine("TX: card skipped, no family mapping, no GPU writes");
            continue;
        };

        // M1: read-only cold-state sample. This must happen on every card -
        // every log in the corpus opens with it, and later stages are judged
        // against what this read shows.
        const m1 = sample.readOnly(gpu);

        // Safety gate runs BEFORE the asset check so the user ALWAYS sees the
        // full gate state on a boot - even a stick with no asset files logs
        // what the guardrails would have said. On a hold the countdown is
        // skipped and stages never fire; on a pass without assets the gate
        // confirms the stick is armed but assets are the next thing to get
        // right. Fail-closed is unchanged either way.
        const gate = safety.gateForWrite(gpu, m1.boot0 orelse 0);

        if (!assets.present(name)) {
            console.printLine("TX: card not touched, family files absent, no GPU writes");
            continue;
        }
        if (gate == .hold) continue;

        // M2/M3: the write stages, each gated on the previous one actually
        // running. Any `.skipped` or `.failed` aborts the card's transaction
        // before the next write.
        if (tx_detach.stage(gpu) != .ran) {
            console.printLine("TX: tx_detach did not run - abandoning transaction, no further writes");
            continue;
        }
        if (tx_fwsec.stage(gpu, name) != .ran) {
            console.printLine("TX: tx_fwsec did not run - abandoning transaction, no further writes");
            continue;
        }
        if (tx_portal.stage(gpu, name) != .ran) {
            console.printLine("TX: tx_portal did not run - abandoning transaction, no further writes");
            continue;
        }
        if (tx_booter.stage(gpu, name) != .ran) {
            console.printLine("TX: tx_booter did not run - abandoning transaction, no further writes");
            continue;
        }

        console.printLine("TX: card unlock sequence completed");
        completed += 1;
    }
    return completed;
}
