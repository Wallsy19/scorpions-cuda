// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA - Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// sbr - Secondary Bus Reset fallback.
//
// Presence of \tx-sbr-on-fail.txt on the boot volume is the opt-in request.
// When allowed and the four-stage transaction left a stage in .failed state,
// and the GPU reads back as unresponsive on PCI config, attemptRecovery walks
// the GPU's UEFI DevicePath to the parent PCI bridge, toggles bit 6 of the
// Bridge Control Register (PCI config 0x3E) around a short stall, and checks
// whether the GPU's vendor ID has come back. SBR puts every device on the
// bridge's secondary bus segment back to power-on state without a cold
// power-cycle. On a discrete GPU in its own PCIe root port the segment is
// just the GPU; the bus-peer enumeration below logs what else would be
// swept so the operator sees what signed up for the reset.
//
// SBR is a RECOVERY fallback, not a safety gate. It is skipped entirely in
// dry-run and in mock-GPU mode, and it is silent when the opt-in file is
// absent (the default).

const std = @import("std");
const uefi = std.os.uefi;
const pci = @import("pci.zig");
const PciIo = @import("pci_io.zig").PciIo;
const files = @import("files.zig");
const console = @import("console.zig");
const dry_run = @import("dry_run.zig");
const mock_gpu = @import("mock_gpu.zig");

const DevicePath = uefi.protocol.DevicePath;
const Handle = uefi.Handle;
const Status = uefi.Status;

/// Single source of truth. Set by load(); read by attemptRecovery and by
/// safety.reportState (through report()).
pub var allowed: bool = false;

var loaded: bool = false;

// 256 bytes of BSS scratch for the truncated DevicePath walk. UEFI DevicePath
// nodes for a GPU rarely exceed a handful of hardware/ACPI nodes; 256 bytes
// is comfortable.
const dp_cap: usize = 256;
var scratch: [dp_cap]u8 align(8) = @splat(0);

// ---------------------------------------------------------------------------
// Opt-in file
// ---------------------------------------------------------------------------

/// True when \tx-sbr-on-fail.txt exists on the boot volume. Content is not
/// read: presence alone is the opt-in.
pub fn requested() bool {
    return files.existsOnBoot(files.utf16("\\tx-sbr-on-fail.txt"));
}

/// Resolve the opt-in once. Idempotent so the orchestrator can call it
/// defensively alongside the other supplement loads.
pub fn load() void {
    if (loaded) return;
    loaded = true;
    allowed = requested();
}

/// One-line status for safety.reportState. Silent when the opt-in file is
/// absent - the default posture is no SBR, and no log line should imply it
/// is lurking in the background on every boot.
pub fn report() void {
    if (!allowed) return;
    console.printLine("SAFETY: tx-sbr-on-fail.txt present - Secondary Bus Reset will be attempted if a stage fails and the GPU is unresponsive");
}

// ---------------------------------------------------------------------------
// Logging helpers (prefixed so SBR lines never blend into TX / TX-DETACH)
// ---------------------------------------------------------------------------

fn logLine(text: []const u8) void {
    console.print("SBR: ");
    console.printLine(text);
}

fn logFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [220]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch {
        logLine("log line truncated");
        return;
    };
    logLine(text);
}

fn bootServices() ?*uefi.tables.BootServices {
    return uefi.system_table.boot_services;
}

// ---------------------------------------------------------------------------
// GPU responsiveness check
// ---------------------------------------------------------------------------

/// Read the GPU's PCI vendor ID through a fresh get_protocol open of its own
/// PciIo. Returns null if the open fails or the config read returns error:
/// treated the same as "not 0x10de" by the caller.
fn readGpuVendor(gpu_handle: Handle) ?u16 {
    const bs = bootServices() orelse return null;
    const io = (bs.openProtocol(PciIo, gpu_handle, .{
        .get_protocol = .{ .agent = uefi.handle },
    }) catch return null) orelse return null;
    var value: u16 = 0;
    const st = io.pci.read(io, .u16, 0x00, 1, &value);
    if (st != .success) return null;
    return value;
}

// ---------------------------------------------------------------------------
// DevicePath walking: build a path that is the GPU's DevicePath minus its
// trailing PCI node, so LocateDevicePath resolves to the parent bridge.
// ---------------------------------------------------------------------------

const t_end: u8 = 0x7f;
const t_hw: u8 = 0x01;
const st_pci: u8 = 0x01;

/// Returns a slice of `scratch` holding the GPU's DevicePath truncated by
/// its final PCI node, terminated with an end_entire node. Null when the
/// GPU has no DevicePath, the path exceeds dp_cap, the trailing node is
/// not a PCI hardware node, or the path has no non-end nodes to truncate.
fn buildParentPath(gpu_handle: Handle) ?[]u8 {
    const bs = bootServices() orelse return null;
    const dp = (bs.openProtocol(DevicePath, gpu_handle, .{
        .get_protocol = .{ .agent = uefi.handle },
    }) catch return null) orelse return null;

    const base: [*]const u8 = @ptrCast(dp);
    var last_off: ?usize = null;
    var off: usize = 0;
    while (off + 4 <= dp_cap) {
        const t = base[off];
        const len = @as(usize, base[off + 2]) | (@as(usize, base[off + 3]) << 8);
        if (len < 4 or off + len > dp_cap) return null;
        if (t == t_end) {
            const l = last_off orelse return null;
            if (base[l] != t_hw or base[l + 1] != st_pci) {
                logLine("last device-path node is not a PCI hardware node - refusing to guess parent");
                return null;
            }
            if (l + 4 > dp_cap) return null;
            @memcpy(scratch[0..l], base[0..l]);
            scratch[l] = t_end;
            scratch[l + 1] = 0xff; // end_entire
            scratch[l + 2] = 4;
            scratch[l + 3] = 0;
            return scratch[0 .. l + 4];
        }
        last_off = off;
        off += len;
    }
    return null;
}

/// Find the parent bridge handle via LocateDevicePath. The Zig wrapper
/// advances the device-path pointer to the next node after the match; for
/// our truncated path that should be the terminating end node, meaning the
/// resolved handle's own DevicePath exactly matches the truncated prefix -
/// i.e. a real parent bridge, not something further up the tree.
fn findBridgeHandle(gpu_handle: Handle) ?Handle {
    const bs = bootServices() orelse return null;
    const truncated = buildParentPath(gpu_handle) orelse return null;
    const dp_ptr: *const DevicePath = @alignCast(@ptrCast(truncated.ptr));
    const result = (bs.locateDevicePath(dp_ptr, PciIo) catch {
        logLine("LocateDevicePath failed on truncated GPU path");
        return null;
    }) orelse {
        logLine("LocateDevicePath found no handle for truncated GPU path");
        return null;
    };
    const remaining = result[0];
    const rbytes: [*]const u8 = @ptrCast(remaining);
    if (rbytes[0] != t_end) {
        logLine("LocateDevicePath left non-end remainder - ambiguous parent, refusing SBR");
        return null;
    }
    return result[1];
}

// ---------------------------------------------------------------------------
// Bus-segment peer enumeration (information only - we proceed either way)
// ---------------------------------------------------------------------------

fn logBusPeers(bridge_handle: Handle, gpu_bus: usize) void {
    const bs = bootServices() orelse {
        logLine("cannot enumerate bus segment peers");
        return;
    };
    const handles = (bs.locateHandleBuffer(.{ .by_protocol = &PciIo.guid }) catch {
        logLine("cannot enumerate bus segment peers");
        return;
    }) orelse {
        logLine("cannot enumerate bus segment peers");
        return;
    };
    defer bs.freePool(@ptrCast(@alignCast(handles.ptr))) catch {};

    var peers: usize = 0;
    var peer_buf: [192]u8 = undefined;
    var peer_len: usize = 0;
    for (handles) |h| {
        if (h == bridge_handle) continue;
        const io = (bs.openProtocol(PciIo, h, .{
            .get_protocol = .{ .agent = uefi.handle },
        }) catch continue) orelse continue;
        const loc = io.location() orelse continue;
        if (loc[1] != gpu_bus) continue;
        peers += 1;
        if (peer_len < peer_buf.len) {
            const slice = std.fmt.bufPrint(peer_buf[peer_len..], " {x:0>4}:{x:0>2}:{x:0>2}.{d}", .{
                loc[0], loc[1], loc[2], loc[3],
            }) catch continue;
            peer_len += slice.len;
        }
    }
    if (peers == 0) {
        logLine("bus segment holds only the GPU - no peers will be swept");
    } else {
        logFmt("bus segment peers also swept by SBR:{s}", .{peer_buf[0..peer_len]});
    }
}

// ---------------------------------------------------------------------------
// attemptRecovery - the whole fallback, guard-first then act
// ---------------------------------------------------------------------------

/// Called by tx.run AFTER the four stages and BEFORE chain.startOs. Applies
/// every guard, logs its decision in one line, and either fires SBR on the
/// parent bridge or returns without touching anything. Never propagates a
/// failure: the orchestrator continues to chain-to-OS whatever happens here.
pub fn attemptRecovery(gpu: *const pci.Gpu, any_failed: bool) void {
    if (!allowed) return; // default posture: silent no-op

    if (dry_run.active) {
        logLine("dry-run active, Secondary Bus Reset not issued");
        return;
    }
    if (mock_gpu.active) {
        logLine("mock mode active, Secondary Bus Reset not issued");
        return;
    }
    if (!any_failed) {
        logLine("transaction completed ok, no reset needed");
        return;
    }

    const vid = readGpuVendor(gpu.handle);
    if (vid) |v| {
        if (v != 0xffff) {
            logFmt("GPU reads vendor id 0x{x:0>4}, no reset needed", .{v});
            return;
        }
    }
    // vid is null (config read failed) or 0xffff - GPU is unresponsive.

    const bs = bootServices() orelse {
        logLine("boot services unavailable");
        return;
    };

    const bridge_handle = findBridgeHandle(gpu.handle) orelse {
        logLine("failed to locate parent bridge handle via DevicePath");
        return;
    };

    const bridge_io = (bs.openProtocol(PciIo, bridge_handle, .{
        .get_protocol = .{ .agent = uefi.handle },
    }) catch {
        logLine("failed to open PciIo on parent bridge");
        return;
    }) orelse {
        logLine("failed to open PciIo on parent bridge");
        return;
    };

    if (bridge_io.location()) |loc| {
        logFmt("parent bridge at {x:0>4}:{x:0>2}:{x:0>2}.{d}", .{
            loc[0], loc[1], loc[2], loc[3],
        });
    } else {
        logLine("parent bridge location unavailable");
    }
    logBusPeers(bridge_handle, gpu.bus);

    // 0x3E is Bridge Control only on Type-1; confirm before the write.
    var hdr: u16 = 0;
    if (bridge_io.pci.read(bridge_io, .u16, 0x0E, 1, &hdr) != .success) {
        logLine("parent bridge header type unreadable - refusing SBR");
        return;
    }
    if ((hdr & 0x7f) != 0x01) {
        logFmt("parent handle header type 0x{x:0>2} is not Type-1 - refusing SBR", .{hdr & 0x7f});
        return;
    }
    var buses: u16 = 0;
    if (bridge_io.pci.read(bridge_io, .u16, 0x18, 1, &buses) != .success) {
        logLine("parent bridge bus numbers unreadable - refusing SBR");
        return;
    }
    const secondary: usize = (buses >> 8) & 0xff;
    if (secondary != gpu.bus) {
        logFmt("parent secondary bus 0x{x:0>2} != GPU bus 0x{x:0>2} - refusing SBR", .{ secondary, gpu.bus });
        return;
    }

    // Bridge Control Register at config offset 0x3E (u16).
    var brctl: u16 = 0;
    const read_st = bridge_io.pci.read(bridge_io, .u16, 0x3E, 1, &brctl);
    if (read_st != .success) {
        logLine("bridge control register read failed");
        return;
    }
    logFmt("bridge control register 0x{x:0>4}, asserting Secondary Bus Reset (bit 6)", .{brctl});

    // Assert SBR: set bit 6.
    var brctl_set: u16 = brctl | 0x0040;
    const w1 = bridge_io.pci.write(bridge_io, .u16, 0x3E, 1, &brctl_set);
    if (w1 != .success) {
        logLine("bridge control register write (assert) failed - cold reboot required");
        return;
    }
    // Hold reset asserted for 100 ms. PCIe spec minimum is 1 ms; 100 ms is
    // comfortable for link training on real devices.
    bs.stall(100_000) catch {};

    // Deassert SBR: clear bit 6, preserving the other bits as read.
    var brctl_clear: u16 = brctl & ~@as(u16, 0x0040);
    const w2 = bridge_io.pci.write(bridge_io, .u16, 0x3E, 1, &brctl_clear);
    if (w2 != .success) {
        logLine("bridge control register write (deassert) failed - cold reboot required");
        return;
    }
    // Wait for link training + device settle before probing the GPU back.
    bs.stall(200_000) catch {};

    const after = readGpuVendor(gpu.handle);
    if (after) |v| {
        if (v == 0x10de) {
            logFmt("recovery OK - GPU vendor id came back as {x:0>4}", .{v});
            return;
        }
        logFmt("recovery FAILED - GPU still unresponsive (vendor id 0x{x:0>4}), cold reboot required", .{v});
        return;
    }
    logLine("recovery FAILED - GPU still unresponsive, cold reboot required");
}
