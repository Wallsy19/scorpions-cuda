// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// tx_core — shared types and BAR0 access for every stage after tx_detach.
//
// Ports the subset of upstream `loader/src/tx.rs` that the ignite / portal /
// booter stages depend on: the `TxError` set, the `TxGpu` wrapper around a
// `PciIo` + BAR index, the `inaccessible` poison-value test, and the poll
// loop with "tolerated" vs "hard" timeout semantics (matching unlock_610.c
// falcon_reset, upstream HW bug 3419321).
//
// `inaccessible` treats both 0xffffffff (BAR window torn down) and anything
// with top halfword 0xbadf (PRIV_VIOLATION class sentinels) as "the device
// did not answer". `read32` surfaces that as TxError.EIO; `read32_raw` hands
// the poison value to the caller, so a register where the top half is a
// legitimate data pattern can still be read.

const std = @import("std");
const uefi = std.os.uefi;
const pci = @import("pci.zig");
const PciIo = @import("pci_io.zig").PciIo;
const dry_run = @import("dry_run.zig");
const mock_gpu = @import("mock_gpu.zig");

pub const TxError = error{
    EIO,
    ENodev,
    ETimeout,
    ETimeoutTolerated,
    EInval,
    ERange,
    EBusy,
    EAlready,
    EClaimUnreadable,
    EWarm,
    EClaimFailed,
    ESpinTolerated,
    ECmpFuse,
    ETpcProbe,
    ETpcEdit,
    ETpcUnsupported,
    EWdataProbe,
    ETu11xFuse,
    ETu11xPostFlr,
};

/// The poll iteration step from upstream (usleep_range(50, 100) midpoint).
pub const POLL_STEP_US: u32 = 75;

/// A register value is inaccessible when it is the BAR teardown sentinel
/// (0xffffffff) or any PRIV_VIOLATION-class poison (top halfword 0xbadf).
/// Matches upstream `fn inaccessible` byte-for-byte.
pub fn inaccessible(value: u32) bool {
    return value == 0xffffffff or (value & 0xffff_0000) == 0xbadf_0000;
}

/// A BAR0-backed engine view. Matches upstream `TxGpu<'a>` - this is the
/// handle every write stage of the project takes. The `bar` is the PCI BAR
/// index to use on the PciIo protocol; for every NVIDIA family we target
/// that is BAR 0, so callers normally pass 0.
pub const TxGpu = struct {
    pci: *PciIo,
    bar: u8 = 0,

    pub fn read32(self: TxGpu, off: u32) TxError!u32 {
        if (mock_gpu.active) {
            if (self.bar != 0) return 0;
            const v = mock_gpu.barRead32(@as(u64, off));
            // The mock BAR never returns the BADF/0xffffffff poison values
            // unless something explicitly wrote them; `inaccessible` still
            // runs so a stage that writes a sentinel then reads it back
            // gets the same error path as on real hardware.
            if (inaccessible(v)) return TxError.EIO;
            return v;
        }
        const v = self.pci.barRead32(self.bar, @as(u64, off)) orelse return TxError.EIO;
        if (inaccessible(v)) return TxError.EIO;
        return v;
    }

    /// Raw BAR0 read: the poison word is returned, not turned into an error.
    /// For registers where a BADF value is tolerable and the caller has to
    /// classify it (upstream notes this on the VGA workspace sweep).
    pub fn read32Raw(self: TxGpu, off: u32) u32 {
        if (mock_gpu.active) {
            if (self.bar != 0) return 0;
            return mock_gpu.barRead32(@as(u64, off));
        }
        return self.pci.barRead32(self.bar, @as(u64, off)) orelse 0xffffffff;
    }

    /// THE write path of the whole project. Every mutation of card state is
    /// a call here or through a helper that calls here. If this ever lands
    /// on a card where the caller did not pass every safety gate, that is
    /// a defect in the caller: this function does no checks of its own.
    /// Dry-run intercepts here first; mock-GPU intercepts second, so when
    /// both are active dry-run wins at the write intercept and the mock
    /// BAR is not touched - reads still come from the mock BAR.
    pub fn write32(self: TxGpu, off: u32, value: u32) void {
        if (dry_run.active) {
            dry_run.logBarWrite(self.bar, @as(u64, off), value);
            // Handshake only: dry-run still owns the store; mock still needs
            // STARTCPU to publish WPR2/HALT.
            if (mock_gpu.active and self.bar == 0) mock_gpu.noteDryRunBarWrite(@as(u64, off), value);
            return;
        }
        if (mock_gpu.active) {
            if (self.bar == 0) mock_gpu.barWrite32(@as(u64, off), value);
            return;
        }
        _ = self.pci.barWrite32(self.bar, @as(u64, off), value);
    }

    /// Poll `off` until `read & mask == expect`, up to `budget_us`
    /// microseconds. `timeout_is_failure = false` is the HW-bug-3419321
    /// path: a timeout there is tolerated (reported as a distinct error
    /// so callers can accept it) and the caller decides what to do.
    /// In dry-run the write that would have satisfied this poll did not
    /// happen, so the wait is skipped and success is returned immediately.
    pub fn pollUs(
        self: TxGpu,
        off: u32,
        mask: u32,
        expect: u32,
        budget_us: u32,
        timeout_is_failure: bool,
    ) TxError!void {
        if (dry_run.active) {
            dry_run.logPoll(off, expect);
            return;
        }
        if (mock_gpu.active) {
            // Cheater-poll: if the mock scratch already satisfies the mask,
            // succeed; otherwise write the expected value and succeed anyway.
            // The log line marks every forced completion so no reader can
            // mistake it for real firmware progress. Mock mode is for
            // catching code-path bugs, not firmware semantics. Budget and
            // the tolerated-timeout flag are ignored - a forced completion
            // is always a success in mock.
            if (self.bar == 0) mock_gpu.pollForced(off, mask, expect);
            return;
        }
        const bs = uefi.system_table.boot_services orelse return TxError.EIO;
        const max_iters = budget_us / POLL_STEP_US + 1;
        var i: u32 = 0;
        while (i < max_iters) : (i += 1) {
            const value = self.pci.barRead32(self.bar, @as(u64, off)) orelse return TxError.EIO;
            if (inaccessible(value)) return TxError.EIO;
            if (value & mask == expect) return;
            bs.stall(POLL_STEP_US) catch {};
        }
        return if (timeout_is_failure) TxError.ETimeout else TxError.ETimeoutTolerated;
    }

    /// Build from a pci.Gpu, with BAR 0 as the default (every family we
    /// target lives on BAR 0).
    pub fn fromGpu(gpu: pci.Gpu) TxGpu {
        return .{ .pci = gpu.pci, .bar = 0 };
    }
};
