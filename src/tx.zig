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
//
// Per-stage arm files gate each call. When a later stage is skipped because
// its arm file is absent after an earlier stage returned `.ran`, rollback
// runs in reverse order before this function returns (and therefore before
// chainload). Today only tx_detach has a restore (`restore_vga`).

const std = @import("std");
const uefi = std.os.uefi;
const pci = @import("pci.zig");
const PciIo = @import("pci_io.zig").PciIo;
const family = @import("family.zig");
const assets = @import("assets.zig");
const sample = @import("sample.zig");
const safety = @import("safety.zig");
const console = @import("console.zig");
const dry_run = @import("dry_run.zig");
const files = @import("files.zig");
const manifest = @import("manifest.zig");
const cardlist = @import("cardlist.zig");
const mock_gpu = @import("mock_gpu.zig");
const sbr = @import("sbr.zig");
const tx_detach = @import("tx_detach.zig");
const tx_fwsec = @import("tx_fwsec.zig");
const tx_portal = @import("tx_portal.zig");
const tx_booter = @import("tx_booter.zig");
const tx_core = @import("tx_core.zig");
const tensor_profile = @import("tensor_profile.zig");

const TxGpu = tx_core.TxGpu;

const attr_set: u32 = 1;
const gop_handle_cap: usize = 64;

var detach_restored: bool = false;

fn restoreSavedAttrs(gpu: pci.Gpu, initial_attrs: ?u64) void {
    const mask = initial_attrs orelse return;
    if (dry_run.active) {
        dry_run.logAttributes("set", mask);
        return;
    }
    if (mock_gpu.active) return;
    _ = gpu.pci.attributes(gpu.pci, attr_set, mask, null);
}

fn closeExclusivePci(gpu: pci.Gpu) void {
    if (mock_gpu.active) return;
    const bs = uefi.system_table.boot_services orelse return;
    // One CloseProtocol drops one open. Discovery, pre-claim, exclusive, and
    // SBR vendor probes each open PciIo; cap the drain so a stub that always
    // returns success cannot spin.
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        bs.closeProtocol(gpu.handle, PciIo, uefi.handle, null) catch break;
    }
}

fn reconnectGopAndPci(gpu: pci.Gpu) void {
    if (mock_gpu.active) return;
    // Dry-run M1 never disconnected; ConnectController here would only
    // re-enter an intact stack.
    if (dry_run.active) return;
    const bs = uefi.system_table.boot_services orelse return;
    bs.connectController(gpu.handle, null, null, true) catch {};
    const handles = (bs.locateHandleBuffer(.{ .by_protocol = &uefi.protocol.GraphicsOutput.guid }) catch return) orelse return;
    defer bs.freePool(@ptrCast(@alignCast(handles.ptr))) catch {};
    const n = @min(handles.len, gop_handle_cap);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const gop = handles[i];
        if (!tx_detach.gop_belongs_to_target(gop, gpu.handle)) continue;
        bs.connectController(gop, null, null, true) catch {};
    }
}

fn restoreAfterDetach(gpu: pci.Gpu) void {
    if (detach_restored) return;
    detach_restored = true;
    console.printLine("TX: restoring GOP, attributes, and PciIo after tx_detach");
    if (tx_detach.last_claim) |claim| {
        restoreSavedAttrs(gpu, claim.initial_attrs);
        tx_detach.restore_vga(gpu.pci, claim.initial_attrs);
    }
    closeExclusivePci(gpu);
    reconnectGopAndPci(gpu);
    // Narrow GPU/GOP reconnect already ran. chain.startOs broad-reconnects
    // every non-NVIDIA PciIo handle while last_claim is set; that rebind
    // invalidates the boot stick.
    tx_detach.last_claim = null;
}

/// Undo a successful tx_detach when a later stage is skipped for missing
/// arm. tx_fwsec and tx_booter have no restore in this tree; tx_portal is
/// library-only and changes nothing.
fn rollbackPartialArm(gpu: pci.Gpu, detach_ran: bool) void {
    if (!detach_ran) return;
    console.printLine("TX: partial arm detected - restoring GOP after tx_detach ran");
    restoreAfterDetach(gpu);
}

pub fn run(gpus: []const pci.Gpu) usize {
    // Console is already up (main printed the banner). Parse the manifest
    // once, before any card is sampled, so every later gate and asset load
    // sees the same cached table.
    manifest.load(files.utf16("\\manifest.sha256"));
    cardlist.load(files.utf16("\\tx-tested-cards.txt"));

    // Mock-GPU: load and pre-seed registers before any stage reads BAR0. Both
    // calls are idempotent - main.zig calls load() before findDisplays so the
    // probe can inject the synthetic card, and the call here covers the case
    // where findDisplays was bypassed in a future caller.
    mock_gpu.load();
    mock_gpu.seedRegisters();

    // SBR fallback opt-in: resolve once, read by safety.reportState's status
    // line and by sbr.attemptRecovery at the tail of each card's transaction.
    sbr.load();

    var completed: usize = 0;
    for (gpus) |gpu| {
        // One flush per card, including every `continue` (skip, hold, and
        // `.failed` abort) and the completed-sequence path. Gate state is
        // already printed by the time any of those exits run.
        defer console.flushToStick();

        const name = family.of(gpu.device_id) orelse {
            console.printLine("TX: card skipped, no family mapping, no GPU writes");
            continue;
        };

        // M1: read-only cold-state sample. This must happen on every card -
        // every log in the corpus opens with it, and later stages are judged
        // against what this read shows.
        const m1 = sample.readOnly(gpu);

        // First three gates run BEFORE the asset check so the user ALWAYS
        // sees the full gate state on a boot - even a stick with no asset
        // files logs what the guardrails would have said. The FOURTH gate
        // (the 5 s countdown) runs ONLY if the first three passed AND the
        // family's assets are on the stick, so the "write stage begins"
        // line and 5 s wait are never printed on a run that could never
        // touch the card. Fail-closed is unchanged in every branch.
        const gate3 = safety.reportState(gpu, m1.boot0 orelse 0);
        const arm = safety.armState();

        dry_run.active = dry_run.requested();

        if (!assets.present(name)) {
            console.printLine("TX: card not touched, family files absent, no GPU writes");
            continue;
        }
        if (gate3 == .hold) continue;
        // Active confirmation menu replaces the passive countdown: nothing
        // runs on inaction. Only an explicit ENTER proceeds to the stages;
        // N, R and a missing/erroring console all skip the card untouched.
        // N starts the OS at once, without asking for any further card.
        switch (safety.confirmMenu(arm)) {
            .run => {},
            .normal => {
                console.printLine("TX: card not touched, operator started as usual");
                return completed;
            },
            .report => {
                console.printLine("TX: card not touched, report-only choice");
                continue;
            },
            .no_console => {
                console.printLine("TX: card not touched, no operator confirmation");
                continue;
            },
        }

        // M2/M3: the write stages, each gated on the previous one actually
        // running. Any `.skipped` or `.failed` aborts the card's transaction
        // before the next write. A skip caused by a missing per-stage arm
        // file after an earlier `.ran` triggers rollback before chainload.
        //
        // `any_failed` records whether any stage returned `.failed` (as
        // opposed to `.skipped`). The SBR fallback reads it at the tail of
        // the per-card transaction: a `.failed` stage is the only shape of
        // abort where the card may have been left in a hung state. A
        // `.skipped` abort (missing arm file) never touched the card and
        // needs no recovery.
        var any_failed = false;
        var detach_touched = false;
        detach_restored = false;
        stages: {
            const o_detach = tx_detach.stage(gpu, arm.m1);
            if (o_detach == .failed) any_failed = true;
            if (o_detach == .ran or o_detach == .failed) detach_touched = true;
            if (o_detach != .ran) {
                console.printLine("TX: tx_detach did not run - abandoning transaction, no further writes");
                break :stages;
            }
            const o_fwsec = tx_fwsec.stage(gpu, arm.m2_fwsec, name);
            if (o_fwsec == .failed) any_failed = true;
            if (o_fwsec != .ran) {
                if (!arm.m2_fwsec) rollbackPartialArm(gpu, true);
                console.printLine("TX: tx_fwsec did not run - abandoning transaction, no further writes");
                break :stages;
            }
            const o_portal = tx_portal.stage(gpu, arm.m2_portal, name);
            if (o_portal == .failed) any_failed = true;
            if (o_portal != .ran) {
                if (!arm.m2_portal) rollbackPartialArm(gpu, true);
                console.printLine("TX: tx_portal did not run - abandoning transaction, no further writes");
                break :stages;
            }
            const o_booter = tx_booter.stage(gpu, arm.m3, name);
            if (o_booter == .failed) any_failed = true;
            if (o_booter != .ran) {
                if (!arm.m3) rollbackPartialArm(gpu, true);
                console.printLine("TX: tx_booter did not run - abandoning transaction, no further writes");
                break :stages;
            }

            // M2-tensor: optional host-side selector apply. Runs only when the
            // booter stage landed AND the operator armed it. Same gates as the
            // other write stages (dry-run honoured inside write_selector).
            if (o_booter == .ran and arm.m2_tensor) {
                const profile = tensor_profile.parse(files.utf16("\\arm-m2-tensor.txt"));
                tensor_profile.report(profile);
                const o_tensor = tx_booter.apply_host_selectors(TxGpu.fromGpu(gpu), name, profile);
                if (o_tensor == .failed) any_failed = true;
            }

            console.printLine("TX: card unlock sequence completed");
            completed += 1;
        }

        // SBR fallback: opt-in, and only fires when a stage actually failed
        // AND the GPU reads as unresponsive. Guards are inside attemptRecovery
        // and each produces a single log line; the orchestrator always
        // continues to chain-to-OS whatever SBR decides.
        sbr.attemptRecovery(&gpu, any_failed);
        if (detach_touched) restoreAfterDetach(gpu);
    }
    return completed;
}
