// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// tx_detach — first substantive stage: staged driver detach + exclusive PciIo claim.
// Pure UEFI-protocol work. No GPU BAR/MMIO. Reconnect is not performed here.

const std = @import("std");
const uefi = std.os.uefi;
const pci = @import("pci.zig");
const PciIo = @import("pci_io.zig").PciIo;
const console = @import("console.zig");
const files = @import("files.zig");
const mock_gpu = @import("mock_gpu.zig");
const dry_run = @import("dry_run.zig");

const DevicePath = uefi.protocol.DevicePath;
const GraphicsOutput = uefi.protocol.GraphicsOutput;
const LoadedImage = uefi.protocol.LoadedImage;
const Guid = uefi.Guid;
const Handle = uefi.Handle;
const Status = uefi.Status;

pub const Outcome = enum { skipped, ran, failed };

const dp_cap: usize = 512;
const handle_cap: usize = 64;
const baseline_dwords: usize = 16;
const pci_command: u32 = 0x04;
const attr_get: u32 = 0;
const attr_enable: u32 = 2;
const attr_io_mem_bme: u64 = 0x0700;
const cmd_io_mem_bme: u16 = 0x0007;
const cmd_mem: u16 = 0x0002;
const vga_legacy_mask: u64 = 0x001C;
const cap_id_pm: u8 = 0x01;
const stall_d0_us: usize = 20_000;
const t_end: u8 = 0x7f;

const PmCapScan = union(enum) {
    found: u8,
    absent,
    failed,
};

pub const VGA_ATTR_MASK: u64 = 0x001C;

const guid_driver_binding align(8) = Guid{
    .time_low = 0xce345171,
    .time_mid = 0xba0b,
    .time_high_and_version = 0x11d2,
    .clock_seq_high_and_reserved = 0x8e,
    .clock_seq_low = 0x4f,
    .node = [_]u8{ 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x39 },
};
const guid_component_name align(8) = Guid{
    .time_low = 0x107a772c,
    .time_mid = 0xd5e1,
    .time_high_and_version = 0x11d4,
    .clock_seq_high_and_reserved = 0x9a,
    .clock_seq_low = 0x46,
    .node = [_]u8{ 0x00, 0x90, 0x27, 0x3f, 0xc1, 0x4d },
};
const guid_component_name2 align(8) = Guid{
    .time_low = 0x6a7a5cff,
    .time_mid = 0xe8d9,
    .time_high_and_version = 0x4f70,
    .clock_seq_high_and_reserved = 0xba,
    .clock_seq_low = 0xda,
    .node = [_]u8{ 0x75, 0xab, 0x30, 0x25, 0xce, 0x14 },
};
const guid_bus_override align(8) = Guid{
    .time_low = 0x3bc1b285,
    .time_mid = 0x8a15,
    .time_high_and_version = 0x4a3a,
    .clock_seq_high_and_reserved = 0x8a,
    .clock_seq_low = 0xe8,
    .node = [_]u8{ 0xa4, 0xac, 0x02, 0x8f, 0x68, 0x5d },
};

pub const PmEntry = struct {
    cap: ?u8,
    pmcsr: u16,
    warm: bool,
};

pub const Claim = struct {
    baseline: [baseline_dwords]u32,
    initial_attrs: ?u64,
    target_gop_seen: bool,
    rebuild_allowed: bool,
};

pub const ClaimOpts = struct {
    enable_command: bool = true,
    disconnect: bool = true,
    prior_target_gop_seen: bool = false,
    prior_initial_attrs: ??u64 = null,
};

pub var last_claim: ?Claim = null;
pub var last_pm: ?PmEntry = null;

var parent_dp: [dp_cap]u8 = undefined;
var child_dp: [dp_cap]u8 = undefined;

fn logLine(text: []const u8) void {
    console.print("TX-DETACH: ");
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

fn freePoolPtr(ptr: anytype) void {
    const bs = bootServices() orelse return;
    bs.freePool(@ptrCast(@alignCast(ptr))) catch {};
}

fn handleHex(h: Handle) usize {
    return @intFromPtr(h);
}

fn optHandleHex(h: ?Handle) usize {
    return if (h) |v| @intFromPtr(v) else 0;
}

fn cfgRead16(io: *PciIo, offset: u32) ?u16 {
    return io.cfgRead16(offset);
}

fn cfgRead32(io: *PciIo, offset: u32) ?u32 {
    return io.cfgRead32(offset);
}

fn cfgWrite16(io: *PciIo, offset: u32, value: u16) bool {
    // Dry-run intercept. These helpers bypass the Zig wrappers in pci_io.zig
    // so the dry_run check inside cfgWrite16/cfgWriteN there does not apply;
    // without this gate a dry-run on real hardware would still toggle the PCI
    // command register during tx_detach.
    if (dry_run.active) {
        dry_run.logCfgWrite(offset, value);
        return true;
    }
    var v = value;
    return io.pci.write(io, .u16, offset, 1, &v) == .success;
}

fn attributesGet(io: *PciIo) ?u64 {
    var attrs: u64 = 0;
    if (io.attributes(io, attr_get, 0, &attrs) != .success) return null;
    return attrs;
}

fn attributesEnable(io: *PciIo, mask: u64) Status {
    // Dry-run intercept. attributes() toggles PCI command-register bits
    // (memory decode, bus master, VGA palette snoop). The bits are volatile
    // and cleared on cold reboot, but dry-run must still log instead of
    // writing them so the "no GPU state change" promise holds in full.
    if (dry_run.active) {
        dry_run.logAttributes("enable", mask);
        return .success;
    }
    return io.attributes(io, attr_enable, mask, null);
}

fn openPci(handle: Handle, exclusive: bool) ?*PciIo {
    const bs = bootServices() orelse return null;
    if (exclusive) {
        return (bs.openProtocol(PciIo, handle, .{
            .exclusive = .{ .agent = uefi.handle },
        }) catch return null) orelse return null;
    }
    return (bs.openProtocol(PciIo, handle, .{
        .get_protocol = .{ .agent = uefi.handle },
    }) catch return null) orelse return null;
}

fn copyDevicePath(handle: Handle, buf: *[dp_cap]u8) ?[]const u8 {
    const bs = bootServices() orelse return null;
    const dp = (bs.openProtocol(DevicePath, handle, .{
        .get_protocol = .{ .agent = uefi.handle },
    }) catch return null) orelse return null;
    // EFI DevicePath protocol publishes no length. Cap the walk at dp_cap and
    // treat a missing END before that conservative max as failure.
    const src_max: usize = dp_cap;
    const base: [*]const u8 = @ptrCast(dp);
    var off: usize = 0;
    while (off + 4 <= src_max) {
        const len = @as(usize, base[off + 2]) | (@as(usize, base[off + 3]) << 8);
        if (len < 4 or off + len > src_max) return null;
        const ended = base[off] == t_end;
        off += len;
        if (ended) {
            @memcpy(buf[0..off], base[0..off]);
            return buf[0..off];
        }
    }
    return null;
}

fn openCount(handle: Handle) usize {
    const bs = bootServices() orelse return 0;
    const per = bs.protocolsPerHandle(handle) catch return 0;
    defer freePoolPtr(per.ptr);
    return per.len;
}

pub fn path_belongs_to(parent: []const u8, child: []const u8) bool {
    var body: usize = 0;
    var nodes: usize = 0;
    var i: usize = 0;
    while (i + 4 <= parent.len) {
        const len = @as(usize, parent[i + 2]) | (@as(usize, parent[i + 3]) << 8);
        if (len < 4 or i + len > parent.len or parent[i] == t_end) break;
        body = i + len;
        nodes += 1;
        i += len;
    }
    if (nodes == 0) return false;
    return child.len >= body and std.mem.eql(u8, child[0..body], parent[0..body]);
}

pub fn device_path_bytes(handle: Handle, buf: *[dp_cap]u8) ?[]const u8 {
    return copyDevicePath(handle, buf);
}

pub fn gop_belongs_to_target(gop: Handle, pci_handle: Handle) bool {
    const p = copyDevicePath(pci_handle, &parent_dp) orelse return false;
    const g = copyDevicePath(gop, &child_dp) orelse return false;
    return path_belongs_to(p, g);
}

fn guidName(g: Guid) []const u8 {
    if (g.eql(PciIo.guid)) return "PciIo";
    if (g.eql(GraphicsOutput.guid)) return "GraphicsOutput";
    if (g.eql(DevicePath.guid)) return "DevicePath";
    if (g.eql(LoadedImage.guid)) return "LoadedImage";
    if (g.eql(guid_driver_binding)) return "DriverBinding";
    if (g.eql(guid_component_name)) return "ComponentName";
    if (g.eql(guid_component_name2)) return "ComponentName2";
    if (g.eql(guid_bus_override)) return "BusSpecificDriverOverride";
    return "";
}

fn logOpeners(label: []const u8, handle: Handle, guid: *const Guid) void {
    const bs = bootServices() orelse return;
    var entries: [*]uefi.tables.ProtocolInformationEntry = undefined;
    var n: usize = 0;
    const st = bs._openProtocolInformation(handle, guid, &entries, &n);
    if (st != .success) {
        logFmt("DIAG {s}: handle=0x{x} OpenProtocolInformation {s}", .{ label, handleHex(handle), @tagName(st) });
        return;
    }
    defer freePoolPtr(entries);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const e = entries[i];
        var image_note_buf: [48]u8 = undefined;
        var image_note: []const u8 = "";
        if (e.agent_handle) |agent| {
            if (bs.openProtocol(LoadedImage, agent, .{
                .get_protocol = .{ .agent = uefi.handle },
            })) |maybe_li| {
                if (maybe_li) |li| {
                    image_note = std.fmt.bufPrint(&image_note_buf, " image=0x{x}+0x{x}", .{
                        @intFromPtr(li.image_base),
                        li.image_size,
                    }) catch "";
                }
            } else |_| {}
        }
        logFmt("DIAG {s}: handle=0x{x} agent=0x{x} controller=0x{x} attr=0x{x} count={d}{s}", .{
            label,
            handleHex(handle),
            optHandleHex(e.agent_handle),
            optHandleHex(e.controller_handle),
            @intFromEnum(e.attributes),
            e.open_count,
            image_note,
        });
    }
}

pub fn log_handle_inventory(label: []const u8, handle: Handle) void {
    const bs = bootServices() orelse {
        logFmt("DIAG {s}: handle=0x{x} boot services unavailable", .{ label, handleHex(handle) });
        return;
    };
    const per = bs.protocolsPerHandle(handle) catch |err| {
        logFmt("DIAG {s}: handle=0x{x} protocols_per_handle failed {s}", .{ label, handleHex(handle), @errorName(err) });
        return;
    };
    defer freePoolPtr(per.ptr);
    logFmt("DIAG {s}: handle=0x{x} {d} protocol(s) installed (reference-count inventory, read-only)", .{
        label,
        handleHex(handle),
        per.len,
    });
    for (per) |gptr| {
        const g = gptr.*;
        const name = guidName(g);
        if (name.len == 0) {
            logFmt("DIAG {s}:   protocol {x:0>8}-{x:0>4}-{x:0>4}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{
                label,
                g.time_low,
                g.time_mid,
                g.time_high_and_version,
                g.clock_seq_high_and_reserved,
                g.clock_seq_low,
                g.node[0],
                g.node[1],
                g.node[2],
                g.node[3],
                g.node[4],
                g.node[5],
            });
        } else {
            logFmt("DIAG {s}:   protocol {s} {x:0>8}-{x:0>4}-{x:0>4}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{
                label,
                name,
                g.time_low,
                g.time_mid,
                g.time_high_and_version,
                g.clock_seq_high_and_reserved,
                g.clock_seq_low,
                g.node[0],
                g.node[1],
                g.node[2],
                g.node[3],
                g.node[4],
                g.node[5],
            });
        }
        var opener_label_buf: [64]u8 = undefined;
        const opener_label = std.fmt.bufPrint(&opener_label_buf, "{s}/openers", .{label}) catch label;
        logOpeners(opener_label, handle, gptr);
    }
}

fn logDisplayTopology(pci_handle: Handle) void {
    logOpeners("PCIIO-OPENERS", pci_handle, &PciIo.guid);
    const bs = bootServices() orelse {
        logLine("DIAG GOP-TOPOLOGY: no GOP handles");
        return;
    };
    const handles = (bs.locateHandleBuffer(.{ .by_protocol = &GraphicsOutput.guid }) catch {
        logLine("DIAG GOP-TOPOLOGY: no GOP handles");
        return;
    }) orelse {
        logLine("DIAG GOP-TOPOLOGY: no GOP handles");
        return;
    };
    defer freePoolPtr(handles.ptr);
    const n = @min(handles.len, handle_cap);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const gop = handles[i];
        const path = copyDevicePath(gop, &child_dp);
        if (path) |p| {
            logFmt("DIAG GOP-TOPOLOGY: handle=0x{x} devpath_len={d} on_target={any} protocols={d}", .{
                handleHex(gop),
                p.len,
                gop_belongs_to_target(gop, pci_handle),
                openCount(gop),
            });
        } else {
            logFmt("DIAG GOP-TOPOLOGY: handle=0x{x} devpath_len=none on_target={any} protocols={d}", .{
                handleHex(gop),
                gop_belongs_to_target(gop, pci_handle),
                openCount(gop),
            });
        }
        logOpeners("GOP-OPENERS", gop, &GraphicsOutput.guid);
    }
}

fn configSnapshot(io: *PciIo) [baseline_dwords]u32 {
    var c: [baseline_dwords]u32 = @splat(0);
    var i: usize = 0;
    while (i < baseline_dwords) : (i += 1) {
        c[i] = io.cfgRead32(@intCast(i * 4)) orelse 0;
    }
    return c;
}

fn findPmCap(io: *PciIo) PmCapScan {
    const cmd_status = cfgRead32(io, 0x04) orelse return .failed;
    if (cmd_status == 0xffff_ffff) return .failed;
    const status: u16 = @truncate(cmd_status >> 16);
    if (status & 0x0010 == 0) return .absent;
    const cap_ptr = cfgRead32(io, 0x34) orelse return .failed;
    if (cap_ptr == 0xffff_ffff) return .failed;
    var offset: u8 = @truncate(cap_ptr);
    if (offset == 0) return .failed;
    var seen: u64 = 0;
    var step: usize = 0;
    while (step < 48) : (step += 1) {
        if (offset == 0) return .absent;
        if (offset < 0x40 or offset > 0xfc or (offset & 3) != 0) return .failed;
        const bit = @as(u64, 1) << @intCast(offset / 4);
        if (seen & bit != 0) return .failed;
        seen |= bit;
        const header = cfgRead32(io, offset) orelse return .failed;
        if (header == 0xffff_ffff) return .failed;
        if (@as(u8, @truncate(header)) == cap_id_pm) return .{ .found = offset };
        offset = @truncate(header >> 8);
    }
    return .failed;
}

fn pmcsrRead(io: *PciIo, cap: u8) ?u16 {
    return cfgRead16(io, @as(u32, cap) + 4);
}

fn pmcsrForceD0(io: *PciIo, cap: u8) bool {
    const cur = pmcsrRead(io, cap) orelse return false;
    if (cur & 0x3 == 0) return true;
    if (!cfgWrite16(io, @as(u32, cap) + 4, cur & ~@as(u16, 0x3))) return false;
    if (bootServices()) |bs| bs.stall(stall_d0_us) catch {};
    if (dry_run.active) {
        logLine("PM: dry-run - planned PMCSR write logged; D0 read-back skipped");
        return true;
    }
    const rb = pmcsrRead(io, cap) orelse return false;
    return rb & 0x3 == 0;
}

pub fn pm_preflight(io: *PciIo) ?PmEntry {
    const cap = switch (findPmCap(io)) {
        .found => |off| off,
        .absent => {
            logLine("PM: no power-management capability - D-state not evaluable");
            return .{ .cap = null, .pmcsr = 0, .warm = false };
        },
        .failed => {
            logLine("PM: config unreadable or capability list corrupt");
            return null;
        },
    };
    const before = pmcsrRead(io, cap) orelse {
        logLine("PM: PMCSR read failed");
        return null;
    };
    const warm = before & 0x3 != 0;
    logFmt("PM: entry PMCSR=0x{x:0>4} state=D{d} (cap@0x{x:0>2})", .{ before, before & 0x3, cap });
    if (warm) {
        logLine("PM: WARM ENTRY (resume/fast-startup handoff, not a POST): the previous session's device context is still in this function; the unlock may not survive the Windows handoff");
    }
    const after_cur = pmcsrRead(io, cap) orelse {
        logLine("PM: PMCSR read failed");
        return null;
    };
    if (!pmcsrForceD0(io, cap)) {
        if (pmcsrRead(io, cap)) |rb| {
            logFmt("PM: D0 request did NOT stick (PMCSR 0x{x:0>4} -> 0x{x:0>4}, state=D{d})", .{ after_cur, rb, rb & 0x3 });
        } else {
            logLine("PM: D0 request did NOT stick (PMCSR read failed)");
        }
        return null;
    }
    if (dry_run.active) {
        logLine("PM: dry-run - D0 read-back skipped (writes intercepted)");
    } else {
        const verified = pmcsrRead(io, cap) orelse {
            logLine("PM: D0 read-back failed");
            return null;
        };
        logFmt("PM: D0 verified (PMCSR=0x{x:0>4})", .{verified});
    }
    return .{ .cap = cap, .pmcsr = before, .warm = warm };
}

fn locateGops(out: *[handle_cap]Handle) ?usize {
    const bs = bootServices() orelse return null;
    const handles = (bs.locateHandleBuffer(.{ .by_protocol = &GraphicsOutput.guid }) catch return null) orelse return 0;
    defer freePoolPtr(handles.ptr);
    if (handles.len > handle_cap) {
        logFmt("GOP handle list {d} exceeds cap {d}", .{ handles.len, handle_cap });
        return null;
    }
    var i: usize = 0;
    while (i < handles.len) : (i += 1) out[i] = handles[i];
    return handles.len;
}

fn disconnectLogged(handle: Handle, kind: []const u8, before: usize) void {
    if (dry_run.active) {
        logFmt("DRY: would disconnect {s} handle 0x{x} protocols {d}", .{ kind, handleHex(handle), before });
        return;
    }
    const bs = bootServices() orelse {
        logFmt("{s} disconnect status boot-services-missing protocols {d} -> {d}", .{ kind, before, before });
        return;
    };
    bs.disconnectController(handle, null, null) catch |err| {
        const after = openCount(handle);
        logFmt("{s} disconnect status {s} protocols {d} -> {d}", .{ kind, @errorName(err), before, after });
        return;
    };
    const after = openCount(handle);
    logFmt("{s} disconnect status SUCCESS protocols {d} -> {d}", .{ kind, before, after });
}

fn reconnectLogged(handle: Handle, kind: []const u8) void {
    if (dry_run.active) {
        logFmt("DRY: would reconnect {s} handle 0x{x}", .{ kind, handleHex(handle) });
        return;
    }
    const bs = bootServices() orelse {
        logFmt("{s} reconnect status boot-services-missing", .{kind});
        return;
    };
    bs.connectController(handle, null, null, true) catch |err| {
        logFmt("{s} reconnect status {s}", .{ kind, @errorName(err) });
        return;
    };
    logFmt("{s} reconnect status SUCCESS", .{kind});
}

fn reconnectDropped(pci_handle: Handle, gops: []const Handle, pci_disconnected: bool) void {
    var i: usize = 0;
    while (i < gops.len) : (i += 1) reconnectLogged(gops[i], "GOP");
    if (pci_disconnected) reconnectLogged(pci_handle, "PCI");
}

pub fn detach_and_claim(pci_handle: Handle) ?Claim {
    return detach_and_claim_opts(pci_handle, .{});
}

pub fn detach_and_claim_opts(pci_handle: Handle, opts: ClaimOpts) ?Claim {
    // Mock-GPU short-circuit. The synthetic card has no real UEFI handle, so
    // openProtocol / DisconnectController / the direct io.attributes and
    // io.pci.write calls below would hit undefined function pointers or an
    // invalid handle. Log the shape of the work the real path would have
    // done and return a plausible Claim so the orchestrator continues into
    // tx_fwsec / tx_portal / tx_booter, whose BAR0 and DMA work is all
    // mock-backed. The returned Claim has an empty baseline and no initial
    // attributes to restore - the mock card has no prior state to preserve.
    if (mock_gpu.active) {
        logLine("MOCK: tx_detach would open PciIo, disconnect driver, claim exclusive on BDF 0000:00:00.0");
        return .{
            .baseline = @splat(0),
            .initial_attrs = null,
            .target_gop_seen = false,
            .rebuild_allowed = opts.disconnect,
        };
    }
    logLine("staged console/driver detach begin (TOTORONG craft)");
    logDisplayTopology(pci_handle);

    const initial_attrs: ?u64 = blk: {
        if (opts.prior_initial_attrs) |carried| {
            logFmt("pre-claim attributes carried from the ReBAR claim raw=0x{x} (VGA legacy subset 0x{x})", .{
                carried orelse 0,
                (carried orelse 0) & vga_legacy_mask,
            });
            break :blk carried;
        }
        const io = openPci(pci_handle, false) orelse {
            logLine("pre-claim attribute capture failed");
            break :blk null;
        };
        const attrs = attributesGet(io);
        logFmt("pre-claim attributes raw=0x{x} (VGA legacy subset 0x{x} = 0x001C mask; 0x0300 alone means IO|MEM decode with no legacy VGA routing)", .{
            attrs orelse 0,
            (attrs orelse 0) & vga_legacy_mask,
        });
        break :blk attrs;
    };

    var gop_buf: [handle_cap]Handle = undefined;
    const gop_n = locateGops(&gop_buf);

    const force_gop_disconnect = files.existsOnBoot(files.utf16("\\gop-disconnect-all.txt"));
    if (force_gop_disconnect) {
        logLine("\\gop-disconnect-all.txt present - disconnecting every GOP handle (v0.2.0 behavior)");
    }

    var target_gop_seen = if (opts.disconnect) opts.prior_target_gop_seen else blk: {
        logLine("disconnect = off (claim-first ablation) - zero DisconnectController calls this round; console and vendor drivers stay bound, console mirror stays live");
        log_handle_inventory("CLAIM-FIRST-PRE", pci_handle);
        break :blk true;
    };

    var dropped_gops: [handle_cap]Handle = undefined;
    var dropped_gop_n: usize = 0;
    var pci_disconnected = false;

    if (opts.disconnect) {
        if (gop_n) |n| {
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const gop = gop_buf[i];
                if (!force_gop_disconnect and !gop_belongs_to_target(gop, pci_handle)) {
                    logFmt("GOP handle 0x{x} is not on the target GPU (multi-GPU) - left untouched, its console stays alive", .{handleHex(gop)});
                    continue;
                }
                target_gop_seen = true;
                const before = openCount(gop);
                logFmt("stage GOP handle 0x{x} protocols {d}", .{ handleHex(gop), before });
                // Mute is logged only: this tree has no file logger, and ConOut is the operator's remaining view after GOP Stop().
                logLine("console mirror MUTED until reconnect");
                disconnectLogged(gop, "GOP", before);
                if (!dry_run.active) {
                    dropped_gops[dropped_gop_n] = gop;
                    dropped_gop_n += 1;
                }
            }
        } else {
            logLine("no GOP handles (headless?) - console stages skipped");
        }

        log_handle_inventory("PRE-DISCONNECT", pci_handle);
        const before = openCount(pci_handle);
        disconnectLogged(pci_handle, "PCI", before);
        pci_disconnected = !dry_run.active;
        log_handle_inventory("POST-DISCONNECT", pci_handle);
        logDisplayTopology(pci_handle);
    }

    const claimed = blk: {
        const bs = bootServices() orelse {
            logLine("EXCLUSIVE claim failed boot services unavailable (a driver still holds the device?)");
            break :blk null;
        };
        // Dry-run leaves drivers bound, so Exclusive would ACCESS_DENIED on
        // this TU104 (PciIo opener attr=0x10). GetProtocol is enough for the
        // later BAR/config reads.
        if (dry_run.active) {
            logLine("DRY: would claim PciIo exclusive");
            const opened = bs.openProtocol(PciIo, pci_handle, .{
                .get_protocol = .{ .agent = uefi.handle },
            }) catch |err| {
                logFmt("GetProtocol open failed {s}", .{@errorName(err)});
                break :blk null;
            };
            break :blk opened;
        }
        const opened = bs.openProtocol(PciIo, pci_handle, .{
            .exclusive = .{ .agent = uefi.handle },
        }) catch |err| {
            logFmt("EXCLUSIVE claim failed {s} (a driver still holds the device?)", .{@errorName(err)});
            break :blk null;
        };
        break :blk opened;
    };
    const io = claimed orelse {
        if (!opts.disconnect) {
            log_handle_inventory("CLAIM-BLOCKERS", pci_handle);
            logLine("claim-first verdict: the untouched stack BLOCKS the claim - blockers above; disconnecting was the legacy workaround for exactly these holders");
        }
        if (opts.disconnect) {
            reconnectDropped(pci_handle, dropped_gops[0..dropped_gop_n], pci_disconnected);
            last_claim = .{
                .baseline = @splat(0),
                .initial_attrs = initial_attrs,
                .target_gop_seen = target_gop_seen,
                .rebuild_allowed = opts.disconnect,
            };
        }
        return null;
    };
    if (dry_run.active) {
        logLine("DRY: PciIo opened GetProtocol (exclusive claim skipped)");
    } else {
        logLine("PciIo EXCLUSIVE claimed");
    }
    if (!opts.disconnect) {
        logLine("claim-first verdict: the untouched stack did NOT block the claim - DisconnectController was NOT required to claim (D#297 finding; disconnect falsified as a claim prerequisite on this boot)");
    }

    if (opts.enable_command) {
        const st = attributesEnable(io, attr_io_mem_bme);
        const cmd = cfgRead16(io, pci_command) orelse {
            logLine("PCI COMMAND read failed after Attributes(Enable)");
            reconnectDropped(pci_handle, dropped_gops[0..dropped_gop_n], pci_disconnected);
            last_claim = .{
                .baseline = configSnapshot(io),
                .initial_attrs = initial_attrs,
                .target_gop_seen = target_gop_seen,
                .rebuild_allowed = opts.disconnect,
            };
            return null;
        };
        logFmt("Attributes(Enable 0x0700) status={s} cmd=0x{x:0>4}", .{ @tagName(st), cmd });
        if (cmd & cmd_io_mem_bme != cmd_io_mem_bme) {
            logFmt("Attributes(Enable) no-op (cmd=0x{x:0>4}) - raw COMMAND write", .{cmd});
            _ = cfgWrite16(io, pci_command, cmd | cmd_io_mem_bme);
            const cmd2 = cfgRead16(io, pci_command) orelse {
                logLine("PCI COMMAND read failed after raw COMMAND write");
                reconnectDropped(pci_handle, dropped_gops[0..dropped_gop_n], pci_disconnected);
                last_claim = .{
                    .baseline = configSnapshot(io),
                    .initial_attrs = initial_attrs,
                    .target_gop_seen = target_gop_seen,
                    .rebuild_allowed = opts.disconnect,
                };
                return null;
            };
            logFmt("raw COMMAND write result cmd=0x{x:0>4}", .{cmd2});
        }
    } else {
        const cmd = cfgRead16(io, pci_command) orelse {
            logLine("PCI COMMAND read failed (COMMAND writes held out)");
            reconnectDropped(pci_handle, dropped_gops[0..dropped_gop_n], pci_disconnected);
            last_claim = .{
                .baseline = configSnapshot(io),
                .initial_attrs = initial_attrs,
                .target_gop_seen = target_gop_seen,
                .rebuild_allowed = opts.disconnect,
            };
            return null;
        };
        logFmt("endpoint COMMAND writes held OUT (ablation) - cmd stays 0x{x:0>4}", .{cmd});
    }

    const baseline = configSnapshot(io);
    logFmt("config baseline (vendor=0x{x:0>4} dev=0x{x:0>4} cmd=0x{x:0>4} - MEM={any} BME={any})", .{
        baseline[0] & 0xffff,
        baseline[0] >> 16,
        baseline[1] & 0xffff,
        baseline[1] & 0x2 != 0,
        baseline[1] & 0x4 != 0,
    });
    if (opts.enable_command and baseline[1] & 0x2 == 0) {
        if (dry_run.active) {
            logLine("PCI command MEMORY bit did not stick - expected under dry-run (writes intercepted); continuing the orchestration check");
        } else {
            logLine("PCI command MEMORY bit did not stick after both enable paths");
            reconnectDropped(pci_handle, dropped_gops[0..dropped_gop_n], pci_disconnected);
            last_claim = .{
                .baseline = baseline,
                .initial_attrs = initial_attrs,
                .target_gop_seen = target_gop_seen,
                .rebuild_allowed = opts.disconnect,
            };
            return null;
        }
    }
    return .{
        .baseline = baseline,
        .initial_attrs = initial_attrs,
        .target_gop_seen = target_gop_seen,
        .rebuild_allowed = opts.disconnect,
    };
}

pub fn restore_vga(io: *PciIo, initial_attrs: ?u64) void {
    // Mock-GPU: the real path calls io.attributes() and cfgRead16() directly
    // on the PciIo function pointers. mock_pci_io's attributes pointer is
    // undefined, so guard here instead of relying on the Zig-wrapper mock
    // short-circuit (restore_vga goes via raw io.attributes).
    if (mock_gpu.active) {
        logFmt("MOCK: tx_detach would restore VGA attributes 0x{x} on BDF 0000:00:00.0 (no real card)", .{
            (initial_attrs orelse 0) & VGA_ATTR_MASK,
        });
        return;
    }
    const vga = (initial_attrs orelse 0) & VGA_ATTR_MASK;
    if (vga == 0) {
        logFmt("VGA-RESTORE: pre-claim VGA subset empty (raw=0x{x}) - chain-2 cannot engage on this board; IO|MEMORY-only (0x300) is the usual shape, not proof of no legacy-VGA conflict", .{
            initial_attrs orelse 0,
        });
        return;
    }
    const st = attributesEnable(io, vga);
    logFmt("VGA-RESTORE: VGA attributes 0x{x} Enable={s}", .{ vga, @tagName(st) });
    const cmd = cfgRead16(io, pci_command) orelse {
        logLine("VGA-RESTORE: WARNING command read failed");
        return;
    };
    if (cmd & cmd_mem == 0) {
        logFmt("VGA-RESTORE: WARNING command=0x{x:0>4} - MEMORY decode off", .{cmd});
    }
}

pub fn stage(gpu: pci.Gpu, armed: bool) Outcome {
    if (!armed) return .skipped;
    last_claim = null;
    last_pm = null;
    if (bootServices() == null) {
        logLine("boot services unavailable");
        return .failed;
    }
    if (!files.existsOnBoot(files.utf16("\\tx-no-pm-preflight.txt"))) {
        const pm = pm_preflight(gpu.pci) orelse {
            logLine("PM preflight: device refuses D0");
            return .failed;
        };
        last_pm = pm;
    } else {
        logLine("\\tx-no-pm-preflight.txt present - PM preflight skipped (guarded-overlay parity, one PMCSR write)");
    }
    const claim = detach_and_claim_opts(gpu.handle, .{}) orelse {
        logLine("exclusive claim failed");
        return .failed;
    };
    last_claim = claim;
    logLine("detach+claim ok");
    return .ran;
}
