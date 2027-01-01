// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const std = @import("std");
const uefi = std.os.uefi;
const console = @import("console.zig");
const pci = @import("pci.zig");
const tx_detach = @import("tx_detach.zig");
const files = @import("files.zig");
const build_options = @import("build_options");

const DevicePath = uefi.protocol.DevicePath;
const SimpleFileSystem = uefi.protocol.SimpleFileSystem;
const LoadedImage = uefi.protocol.LoadedImage;

// Device-path node header bytes (every node starts type:u8 subtype:u8 len:u16le).
const T_MEDIA: u8 = 0x04;
const ST_FILE: u8 = 0x04;
const ST_HD: u8 = 0x01;
const T_END: u8 = 0x7f;

// EFI_GLOBAL_VARIABLE (8be4df61-93ca-11d2-aa0d-00e098032b8c): where the
// firmware keeps BootOrder / BootCurrent / Boot####.
const global_var align(8) = uefi.Guid{
    .time_low = 0x8be4df61,
    .time_mid = 0x93ca,
    .time_high_and_version = 0x11d2,
    .clock_seq_high_and_reserved = 0xaa,
    .clock_seq_low = 0x0d,
    .node = [_]u8{ 0x00, 0xe0, 0x98, 0x03, 0x2b, 0x8c },
};

/// Private namespace for our own chain-depth variable. Deliberately NOT
/// EFI_GLOBAL_VARIABLE: we never add names to the firmware's global namespace.
const cuda_var align(8) = uefi.Guid{
    .time_low = 0xc0da21c0,
    .time_mid = 0x5e1f,
    .time_high_and_version = 0x4a37,
    .clock_seq_high_and_reserved = 0x9b,
    .clock_seq_low = 0x74,
    .node = [_]u8{ 0x43, 0x48, 0x41, 0x49, 0x4e, 0x00 },
};

/// How many nested instances of ourselves are tolerated before we refuse to
/// chain at all. Depth 0 is the instance the firmware started.
const max_chain_depth: u8 = 2;

const Candidate = struct {
    path: [*:0]const u16,
    label: []const u8,
};

// Global priority order: Windows first, then the common Linux loaders. The
// loader tries each candidate across every volume before moving to the next,
// so bootmgfw on any disk wins over a Linux shim on another.
const candidates = [_]Candidate{
    .{ .path = files.utf16("\\EFI\\Microsoft\\Boot\\bootmgfw.efi"), .label = "Windows" },
    .{ .path = files.utf16("\\EFI\\ubuntu\\shimx64.efi"), .label = "Ubuntu shim" },
    .{ .path = files.utf16("\\EFI\\ubuntu\\grubx64.efi"), .label = "Ubuntu GRUB" },
    .{ .path = files.utf16("\\EFI\\fedora\\shimx64.efi"), .label = "Fedora shim" },
    .{ .path = files.utf16("\\EFI\\fedora\\grubx64.efi"), .label = "Fedora GRUB" },
    .{ .path = files.utf16("\\EFI\\debian\\shimx64.efi"), .label = "Debian shim" },
    .{ .path = files.utf16("\\EFI\\arch\\grubx64.efi"), .label = "Arch GRUB" },
    .{ .path = files.utf16("\\EFI\\Manjaro\\grubx64.efi"), .label = "Manjaro GRUB" },
    .{ .path = files.utf16("\\EFI\\opensuse\\shimx64.efi"), .label = "openSUSE shim" },
    // Kali ships two directory spellings in the field; the long one is what
    // upstream issue #242 actually booted on a Legion Pro 7.
    .{ .path = files.utf16("\\EFI\\Kali_GNU-Linux\\grubx64.efi"), .label = "Kali GRUB" },
    .{ .path = files.utf16("\\EFI\\kali\\grubx64.efi"), .label = "Kali GRUB (short)" },
    .{ .path = files.utf16("\\EFI\\gentoo\\grubx64.efi"), .label = "Gentoo GRUB" },
    .{ .path = files.utf16("\\EFI\\grub\\grubx64.efi"), .label = "GRUB" },
    .{ .path = files.utf16("\\EFI\\systemd\\systemd-bootx64.efi"), .label = "systemd-boot" },
    .{ .path = files.utf16("\\EFI\\limine\\limine_x64.efi"), .label = "Limine" },
    .{ .path = files.utf16("\\EFI\\refind\\refind_x64.efi"), .label = "rEFInd" },
    .{ .path = files.utf16("\\EFI\\shim\\shimx64.efi"), .label = "shim" },
};

const generic = files.utf16("\\EFI\\BOOT\\BOOTX64.EFI");

/// Current nesting depth, from our private volatile variable. Absent or
/// unreadable means 0: a missing variable must never block the first chain.
fn chainDepth() u8 {
    var buf: [1]u8 = undefined;
    const rt = uefi.system_table.runtime_services;
    const res = rt.getVariable(files.utf16("ScorpionsCudaChainDepth"), &cuda_var, &buf) catch return 0;
    const d = res orelse return 0;
    if (d[0].len < 1) return 0;
    return d[0][0];
}

/// Record that we are about to hand control to another image. Volatile and
/// boot-service-only: it never reaches NVRAM flash and is gone after a reboot
/// or power cycle, so a crashed run cannot leave the next boot blocked.
fn setChainDepth(d: u8) bool {
    const rt = uefi.system_table.runtime_services;
    const data = [_]u8{d};
    rt.setVariable(files.utf16("ScorpionsCudaChainDepth"), &cuda_var, .{
        .bootservice_access = true,
    }, &data) catch return false;
    return true;
}

pub fn startOs() uefi.Status {
    if (comptime build_options.sim) {
        @import("sim/bs.zig").markStartOsReached();
    }
    const bs = uefi.system_table.boot_services orelse return .unsupported;

    // Fail-safe against chaining into ourselves. The own-volume fingerprint
    // only stops a self-relaunch on ONE volume: with our image present at the
    // generic path on two volumes, each instance correctly skips its own volume
    // and starts the other one's copy. StartImage nests rather than returns, so
    // that grows boot-services memory until the firmware dies and no OS ever
    // starts (reproduced in QEMU: 15 levels in 75 s). Upstream has the same
    // hole. A depth counter bounds it whatever the path - including a copy
    // renamed over a candidate such as bootmgfw.efi, which the own-volume and
    // own-image checks would both miss.
    const depth = chainDepth();
    if (depth >= max_chain_depth) {
        console.printLine("CHAIN: nested chain depth limit reached - refusing to chain further");
        console.printLine("CHAIN: a copy of this loader is probably installed on more than one volume");
        console.printLine("CHAIN: the GPU is in a normal cold state - start an OS from the firmware boot menu");
        return .aborted;
    }
    // Probe the variable store by writing the depth we just read back to it.
    // If firmware refuses our private-GUID variable, the counter cannot arm in
    // a nested copy, so the one pass that usually finds ourselves (pass 2, the
    // generic path) must not run.
    const depth_guard_ok = setChainDepth(depth);
    if (!depth_guard_ok) {
        console.printLine("CHAIN: firmware refused the chain-depth variable - generic fallback will be skipped");
    }

    // reconnect() re-binds every non-GPU PCI controller to undo the cascade a
    // tx_detach disconnect leaves behind. It also re-binds the USB controller
    // the boot stick lives on, which invalidates the log's boot-volume handle
    // (bootRoot re-resolves it from LoadedImage.device_handle on every flush)
    // and, when an upstream loader such as Rebar chained to us, disturbs the
    // PCI layout that loader set up. When no detach claimed the card this boot
    // there is nothing to undo, so skip it entirely: the stick's filesystem
    // stays valid (the chain passes below can still write the log) and an
    // upstream loader's work is left intact. Flush first regardless, so a
    // reconnect that does run cannot swallow the log captured up to here.
    console.flushToStick();
    if (tx_detach.last_claim != null) {
        reconnect(bs);
    }

    const volumes = locateVolumes(bs) orelse {
        console.printLine("CHAIN: no filesystem volumes present - return to the firmware boot menu");
        return .not_found;
    };
    defer bs.freePool(@ptrCast(@alignCast(volumes.ptr))) catch {};

    // Pass 0: operator pin (\chain-target.txt) - tried on every volume before
    // the built-in order. A stale pin never strands the user: it falls through
    // to the default order with a log line (a boot target is not high-stakes).
    // When the chain-depth variable is refused, the recursion counter is
    // dead for this boot. Pass 2 is already skipped for that case, but a copy
    // of this image at a pinned or named path would otherwise still start.
    // Fall back to the device-path fingerprint on passes 0 and 1 so an operator
    // who renamed this image over a candidate path cannot drive an unbounded
    // nest. On firmware that honours the variable this check is skipped, so
    // the author's "operator pathology, bounded by depth" reasoning still
    // governs the normal boot.
    const defend_own_volume = !depth_guard_ok;

    var pinbuf: [260]u16 = undefined;
    if (chainTargetPin(&pinbuf)) |pin| {
        for (volumes) |handle| {
            if (defend_own_volume and isOwnVolume(handle)) {
                console.printLine("CHAIN: pin target on own volume - skipped (recursion guard unavailable)");
                continue;
            }
            if (tryStart(bs, handle, pin, "pinned loader (chain-target.txt)")) |status| return status;
        }
        console.printLine("CHAIN: chain-target.txt pin not found on any volume - default order");
    }

    // Pass 0.5: the firmware's own next boot choice. On a dual-ESP machine the
    // plain volume scan can pick the leftover drive's stale loader; the owner's
    // configured BootOrder beats enumeration order.
    if (firmwareResolvedTarget(bs, volumes)) |status| return status;

    // Pass 1: built-in candidates in global priority order.
    for (candidates) |candidate| {
        for (volumes) |handle| {
            if (defend_own_volume and isOwnVolume(handle)) continue;
            if (tryStart(bs, handle, candidate.path, candidate.label)) |status| return status;
        }
    }

    // Pass 2: the generic removable default, LAST, with a 5 s abort window.
    // This path is usually THIS application, so the own volume is excluded by
    // device-path fingerprint - we must never relaunch ourselves into a loop.
    //
    // A nested instance skips this pass outright. Being nested means another
    // copy of us already took the generic path, so the only thing this pass can
    // still find is a further copy of ourselves; a real OS loader would have
    // been caught by the pin, the firmware's choice, or a named candidate.
    if (depth > 0 or !depth_guard_ok) {
        if (depth > 0) {
            console.printLine("CHAIN: nested instance - generic fallback skipped (self-relaunch guard)");
        } else {
            console.printLine("CHAIN: generic fallback skipped - recursion guard unavailable on this firmware");
        }
        console.printLine("CHAIN: no OS loader found on any volume");
        console.printLine("CHAIN: the GPU is in a normal cold state - start an OS from the firmware boot menu");
        return .not_found;
    }

    for (volumes) |handle| {
        if (isOwnVolume(handle)) {
            console.printLine("CHAIN: generic fallback skipped on own volume");
            continue;
        }
        if (!volumeHasFile(bs, handle, generic)) continue;
        console.printLine("CHAIN: generic loader present - launching in 5 s, press any key to abort to firmware");
        switch (abortWindow(bs, 5)) {
            .timeout => {},
            .key_pressed => {
                console.printLine("CHAIN: aborted by key press - returning to the firmware boot menu");
                return .aborted;
            },
            .no_console => {
                console.printLine("CHAIN: no console input available for the abort window - returning to the firmware boot menu");
                return .aborted;
            },
        }
        if (tryStart(bs, handle, generic, "generic loader")) |status| return status;
    }

    console.printLine("CHAIN: no OS loader found on any volume");
    console.printLine("CHAIN: the GPU is in a normal cold state - start an OS from the firmware boot menu");
    return .not_found;
}

// ---------------------------------------------------------------------------
// Volume enumeration
// ---------------------------------------------------------------------------

/// Locate every SimpleFileSystem volume, with one settle-and-retry when the
/// first pass comes up empty: on lazy Fast-Boot firmware the block-device
/// bindings installed by `reconnect` may still be landing.
fn locateVolumes(bs: *uefi.tables.BootServices) ?[]uefi.Handle {
    if (comptime build_options.sim) {
        if (@import("sim/bs.zig").locateHandleBuffer(.{ .by_protocol = &SimpleFileSystem.guid })) |v| {
            if (v.len > 0) return v;
        }
        console.printLine("CHAIN: no filesystem on the first pass - 300 ms settle + retry");
        bs.stall(300_000) catch {};
        const retry = @import("sim/bs.zig").locateHandleBuffer(.{ .by_protocol = &SimpleFileSystem.guid }) orelse return null;
        if (retry.len == 0) return null;
        return retry;
    }
    if (bs.locateHandleBuffer(.{ .by_protocol = &SimpleFileSystem.guid }) catch null) |v| {
        if (v.len > 0) return v;
        bs.freePool(@ptrCast(@alignCast(v.ptr))) catch {};
    }
    console.printLine("CHAIN: no filesystem on the first pass - 300 ms settle + retry");
    bs.stall(300_000) catch {};
    const v = (bs.locateHandleBuffer(.{ .by_protocol = &SimpleFileSystem.guid }) catch return null) orelse return null;
    if (v.len == 0) {
        bs.freePool(@ptrCast(@alignCast(v.ptr))) catch {};
        return null;
    }
    return v;
}

fn reconnect(bs: *uefi.tables.BootServices) void {
    const handles = blk: {
        if (comptime build_options.sim) {
            break :blk @import("sim/bs.zig").locateHandleBuffer(.{ .by_protocol = &@import("pci_io.zig").PciIo.guid }) orelse return;
        }
        break :blk (bs.locateHandleBuffer(.{ .by_protocol = &@import("pci_io.zig").PciIo.guid }) catch return) orelse return;
    };
    defer bs.freePool(@ptrCast(@alignCast(handles.ptr))) catch {};
    for (handles) |handle| {
        if (pci.isNvidiaDisplay(handle)) continue;
        bs.connectController(handle, null, null, true) catch {};
    }
}

// ---------------------------------------------------------------------------
// Device-path helpers (raw byte walk; nodes are byte-packed and unaligned)
// ---------------------------------------------------------------------------

/// Raw bytes of a device path, including the END node.
fn dpBytes(dp: *const DevicePath) []const u8 {
    const base: [*]const u8 = @ptrCast(dp);
    return base[0..dp.size()];
}

fn nodeLen(bytes: []const u8, off: usize) ?usize {
    if (off + 4 > bytes.len) return null;
    const len = @as(usize, bytes[off + 2]) | (@as(usize, bytes[off + 3]) << 8);
    if (len < 4 or off + len > bytes.len) return null;
    return len;
}

/// Bytes up to (not including) the first media/FILE node, or the END node -
/// i.e. the volume portion of a full device path.
fn prefixBeforeFile(bytes: []const u8) []const u8 {
    var off: usize = 0;
    while (nodeLen(bytes, off)) |len| {
        if (bytes[off] == T_END) break;
        if (bytes[off] == T_MEDIA and bytes[off + 1] == ST_FILE) break;
        off += len;
    }
    return bytes[0..off];
}

/// Bytes with any trailing END node dropped.
fn stripEnd(bytes: []const u8) []const u8 {
    var off: usize = 0;
    while (nodeLen(bytes, off)) |len| {
        if (bytes[off] == T_END) break;
        off += len;
    }
    return bytes[0..off];
}

/// The first hard-drive node (>= 42 bytes) in a node sequence, or null.
fn findHdNode(bytes: []const u8) ?[]const u8 {
    var off: usize = 0;
    while (nodeLen(bytes, off)) |len| {
        if (bytes[off] == T_END) break;
        if (bytes[off] == T_MEDIA and bytes[off + 1] == ST_HD and len >= 42) {
            return bytes[off .. off + len];
        }
        off += len;
    }
    return null;
}

/// HD-node identity match (EDK2 BmMatchPartitionDevicePathNode semantics):
/// partition number, 16-byte signature and the two type bytes. Start/size are
/// geometry, never identity.
fn hdIdentityMatch(vol: []const u8, opt_hd: []const u8) bool {
    if (opt_hd.len < 42) return false;
    const vhd = findHdNode(vol) orelse return false;
    return std.mem.eql(u8, vhd[4..8], opt_hd[4..8]) and
        std.mem.eql(u8, vhd[24..40], opt_hd[24..40]) and
        vhd[40] == opt_hd[40] and vhd[41] == opt_hd[41];
}

fn devicePathOf(handle: uefi.Handle) ?*const DevicePath {
    const bs = uefi.system_table.boot_services orelse return null;
    return (bs.openProtocol(DevicePath, handle, .{
        .get_protocol = .{ .agent = uefi.handle },
    }) catch return null) orelse return null;
}

/// Does this volume match the firmware option's device scope? If the scope
/// carries an HD node we match by partition identity (covers UEFI short-form
/// HD options); otherwise the volume path must be a byte-prefix of the scope.
fn volumeMatchesScope(handle: uefi.Handle, scope: []const u8) bool {
    if (scope.len == 0) return false;
    const dp = devicePathOf(handle) orelse return false;
    const vol = stripEnd(dpBytes(dp));
    if (vol.len == 0) return false;
    if (findHdNode(scope)) |opt_hd| return hdIdentityMatch(vol, opt_hd);
    return vol.len <= scope.len and std.mem.eql(u8, vol, scope[0..vol.len]);
}

// ---------------------------------------------------------------------------
// Own-volume fingerprint (so we never chain ourselves)
// ---------------------------------------------------------------------------

fn loadedImage() ?*const LoadedImage {
    const bs = uefi.system_table.boot_services orelse return null;
    return (bs.openProtocol(LoadedImage, uefi.handle, .{
        .get_protocol = .{ .agent = uefi.handle },
    }) catch return null) orelse return null;
}

/// Is this the volume our own image was launched from? Two independent signals,
/// because neither holds on every firmware: (a) the volume's device path equals
/// our launch path's volume prefix; (b) the loaded-image device handle names
/// this handle. The device-path form is primary - the handle match is not
/// reliable across firmware implementations.
fn isOwnVolume(handle: uefi.Handle) bool {
    if (loadedImage()) |li| {
        // LoadedImage.FilePath is typed non-optional here, but firmware is
        // allowed to leave it NULL - dereferencing it to walk nodes would fault.
        if (@intFromPtr(li.file_path) != 0) {
            const own_prefix = prefixBeforeFile(dpBytes(@ptrCast(li.file_path)));
            if (own_prefix.len > 0) {
                if (devicePathOf(handle)) |dp| {
                    if (std.mem.eql(u8, stripEnd(dpBytes(dp)), own_prefix)) return true;
                }
            }
        }
        if (li.device_handle) |dev| {
            if (dev == handle) return true;
        }
    }
    return false;
}

// ---------------------------------------------------------------------------
// Firmware BootOrder resolution
// ---------------------------------------------------------------------------

fn readVar(name: [*:0]const u16, buf: []u8) ?[]u8 {
    const rt = uefi.system_table.runtime_services;
    const res = rt.getVariable(name, &global_var, buf) catch return null;
    if (res) |r| return r[0];
    return null;
}

fn bootVarName(num: u16, out: *[16]u16) [*:0]const u16 {
    const hex = "0123456789ABCDEF";
    out[0] = 'B';
    out[1] = 'o';
    out[2] = 'o';
    out[3] = 't';
    out[4] = hex[(num >> 12) & 0xf];
    out[5] = hex[(num >> 8) & 0xf];
    out[6] = hex[(num >> 4) & 0xf];
    out[7] = hex[num & 0xf];
    out[8] = 0;
    return out[0..8 :0].ptr;
}

/// A parsed EFI_LOAD_OPTION: the device scope (nodes before the FILE node, may
/// be empty for a bare short-form FILE option) and the loader path copied into
/// an aligned, NUL-terminated buffer (none for a bulk volume option).
const Option = struct {
    scope: []const u8,
    path: ?[*:0]const u16,
};

fn parseOption(data: []const u8, pathbuf: *[260]u16) ?Option {
    // EFI_LOAD_OPTION (UEFI 2.10 §3.1.3): u32 Attributes, u16
    // FilePathListLength, NUL-terminated UCS-2 Description, then FilePathList
    // of exactly FilePathListLength bytes, then OptionalData. The description
    // walk must start at 6, not 4 - starting on FilePathListLength happens to
    // land correctly whenever that field is non-zero (both are u16-aligned and
    // the walk ends on the description's own terminator) but mis-parses when it
    // is zero. Minimum viable option: attrs + length + an empty description.
    if (data.len < 8) return null;
    // LOAD_OPTION_ACTIVE (Attributes bit 0): the owner switched this entry
    // off in firmware setup. Never start it, even if BootOrder still lists it.
    if (data[0] & 0x1 == 0) return null;
    const list_len = @as(usize, data[4]) | (@as(usize, data[5]) << 8);
    var i: usize = 6;
    while (i + 1 < data.len) : (i += 2) {
        if (data[i] == 0 and data[i + 1] == 0) {
            i += 2;
            break;
        }
    } else return null; // description never terminated
    const list_start = i;
    // No device path at all, or a length that runs past the variable: nothing
    // this pass can resolve - skip the option rather than guess.
    if (list_len == 0 or list_start >= data.len) return null;
    // Bound the node walk by FilePathListLength so a missing END node cannot
    // run on into OptionalData.
    const list = data[list_start..@min(data.len, list_start + list_len)];
    // Find the first media/FILE node.
    var off: usize = 0;
    var file_off: ?usize = null;
    while (nodeLen(list, off)) |len| {
        if (list[off] == T_END) break;
        if (list[off] == T_MEDIA and list[off + 1] == ST_FILE) {
            file_off = off;
            break;
        }
        off += len;
    }
    var path: ?[*:0]const u16 = null;
    var scope_end = off; // where the node walk stopped (END or FILE)
    if (file_off) |fo| {
        const flen = nodeLen(list, fo).?;
        // FILE node payload is UCS-2 (unaligned); copy to an aligned buffer.
        const payload = list[fo + 4 .. fo + flen];
        var n: usize = 0;
        var p: usize = 0;
        var truncated = false;
        while (p + 1 < payload.len) : (p += 2) {
            const c = @as(u16, payload[p]) | (@as(u16, payload[p + 1]) << 8);
            if (c == 0) break;
            if (n + 1 >= pathbuf.len) {
                truncated = true;
                break;
            }
            pathbuf[n] = c;
            n += 1;
        }
        pathbuf[n] = 0;
        // The option names a file but we cannot use that name in full. Skip the
        // whole option: falling through with path = null would treat it as a
        // bulk volume choice and boot something the firmware never selected.
        if (truncated or n == 0 or pathbuf[0] != '\\') {
            console.printLine("CHAIN: firmware option has an unusable loader path - skipped");
            return null;
        }
        path = pathbuf[0..n :0].ptr;
        scope_end = fo;
    }
    return .{ .scope = list[0..scope_end], .path = path };
}

/// Walk BootOrder (skipping our own BootCurrent entry) and start the first
/// option that resolves to a real, non-own volume. Returns the launch status,
/// or null to fall through to the built-in candidate scan.
fn firmwareResolvedTarget(bs: *uefi.tables.BootServices, volumes: []uefi.Handle) ?uefi.Status {
    var scratch: [16]u16 = undefined;
    var cur_buf: [8]u8 = undefined;
    const boot_current: ?u16 = blk: {
        const d = readVar(files.utf16("BootCurrent"), &cur_buf) orelse break :blk null;
        if (d.len < 2) break :blk null;
        break :blk @as(u16, d[0]) | (@as(u16, d[1]) << 8);
    };

    var order_buf: [2048]u8 = undefined;
    const order = readVar(files.utf16("BootOrder"), &order_buf) orelse {
        console.printLine("CHAIN: firmware BootOrder unreadable - volume scan");
        return null;
    };

    // Boot#### can carry large OptionalData (Windows Boot Manager's is often
    // several hundred bytes); 4 KiB keeps real entries from being skipped as
    // BufferTooSmall.
    var opt_buf: [4096]u8 = undefined;
    var pathbuf: [260]u16 = undefined;
    var idx: usize = 0;
    while (idx + 1 < order.len) : (idx += 2) {
        const num = @as(u16, order[idx]) | (@as(u16, order[idx + 1]) << 8);
        if (boot_current) |bc| {
            if (num == bc) continue; // our own boot entry
        }
        const name = bootVarName(num, &scratch);
        const data = readVar(name, &opt_buf) orelse continue;
        const opt = parseOption(data, &pathbuf) orelse continue;

        if (opt.scope.len == 0) {
            // Bare short-form FILE option: the firmware searches every volume.
            const path = opt.path orelse continue;
            for (volumes) |handle| {
                if (isOwnVolume(handle)) continue;
                if (!volumeHasFile(bs, handle, path)) continue;
                if (tryStart(bs, handle, path, "firmware boot choice (file)")) |status| return status;
            }
            continue;
        }

        for (volumes) |handle| {
            if (!volumeMatchesScope(handle, opt.scope)) continue;
            if (isOwnVolume(handle)) {
                console.printLine("CHAIN: firmware choice resolves to our own volume - skipped");
                break;
            }
            if (opt.path) |path| {
                if (tryStart(bs, handle, path, "firmware boot choice")) |status| return status;
            } else {
                // Bulk volume option: run the candidate scan on the chosen volume.
                for (candidates) |candidate| {
                    if (tryStart(bs, handle, candidate.path, "firmware volume candidate")) |status| return status;
                }
                if (tryStart(bs, handle, generic, "firmware volume generic")) |status| return status;
            }
            break;
        }
    }
    return null;
}

// ---------------------------------------------------------------------------
// chain-target.txt pin
// ---------------------------------------------------------------------------

/// Parse \chain-target.txt: the first non-empty, non-`#` line is an EFI path
/// (leading `\`, <= 240 chars). Written into `out` as aligned UCS-2. Anything
/// else is None with no fuss - the default order then runs.
fn chainTargetPin(out: *[260]u16) ?[*:0]const u16 {
    // 2 KiB so a comment preamble can't push the real path past readBoot's
    // silent truncation and make a valid pin quietly not apply.
    var raw: [2048]u8 = undefined;
    const data = files.readBoot(files.utf16("\\chain-target.txt"), &raw) orelse return null;
    var it = std.mem.splitAny(u8, data, "\r\n");
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] != '\\') {
            console.printLine("CHAIN: chain-target.txt line lacks a leading backslash - ignored");
            return null;
        }
        if (line.len > 240) {
            console.printLine("CHAIN: chain-target.txt path over 240 chars - ignored");
            return null;
        }
        for (line, 0..) |c, n| out[n] = c;
        out[line.len] = 0;
        return out[0..line.len :0].ptr;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Load / start
// ---------------------------------------------------------------------------

fn volumeHasFile(bs: *uefi.tables.BootServices, handle: uefi.Handle, path: [*:0]const u16) bool {
    const fs = (bs.openProtocol(SimpleFileSystem, handle, .{
        .get_protocol = .{ .agent = uefi.handle },
    }) catch return false) orelse return false;
    const root = fs.openVolume() catch return false;
    defer root.close() catch {};
    return files.existsOn(root, path);
}

fn tryStart(bs: *uefi.tables.BootServices, handle: uefi.Handle, path: [*:0]const u16, label: []const u8) ?uefi.Status {
    const fs = (bs.openProtocol(SimpleFileSystem, handle, .{
        .get_protocol = .{ .agent = uefi.handle },
    }) catch return null) orelse return null;
    const root = fs.openVolume() catch return null;
    defer root.close() catch {};
    if (!files.existsOn(root, path)) return null;

    const dp = (bs.openProtocol(DevicePath, handle, .{
        .get_protocol = .{ .agent = uefi.handle },
    }) catch return null) orelse return null;

    var path_len: usize = 0;
    while (path[path_len] != 0) : (path_len += 1) {}
    const full = dp.createFileDevicePath(uefi.pool_allocator, path[0..path_len]) catch return null;
    defer uefi.pool_allocator.free(@as([*]u8, @ptrCast(@constCast(full)))[0..full.size()]);

    console.print("CHAIN: starting ");
    console.printLine(label);
    // Persist the log before LoadImage/StartImage: once the OS loader runs,
    // UEFI tears down our handles and a later flush cannot open the stick.
    console.flushToStick();
    const image = blk: {
        if (comptime build_options.sim) {
            break :blk @import("sim/bs.zig").loadImage(false, uefi.handle, .{ .device_path = full }) catch {
                console.printLine("CHAIN: LoadImage failed - control stays here, trying the next target");
                return null;
            };
        }
        break :blk bs.loadImage(false, uefi.handle, .{ .device_path = full }) catch {
            console.printLine("CHAIN: LoadImage failed - control stays here, trying the next target");
            return null;
        };
    };
    // Count this hand-off before it happens. If the image we are starting turns
    // out to be another copy of us, that instance reads the raised depth and
    // declines to chain on - whichever pass picked it. Saturating, so a wedged
    // counter can never wrap back round to 0 and re-arm the recursion.
    const now = chainDepth();
    if (!setChainDepth(if (now == 255) 255 else now + 1)) {
        console.printLine("CHAIN: could not record chain depth - a nested copy would not see this hand-off");
    }
    const started = blk: {
        if (comptime build_options.sim) {
            break :blk @import("sim/bs.zig").startImage(image) catch {
                console.printLine("CHAIN: StartImage failed - trying the next target");
                _ = bs.unloadImage(image) catch .success;
                return null;
            };
        }
        break :blk bs.startImage(image) catch {
            // Could not hand control over at all. Return null, not a status: a
            // status is terminal to every caller and would end the chain here,
            // stranding the user when later candidates and volumes are still
            // untried. Give the image back first so the retry has its memory.
            console.printLine("CHAIN: StartImage failed - trying the next target");
            _ = bs.unloadImage(image) catch .success;
            return null;
        };
    };
    // The loader ran and returned. That IS terminal: it had control and gave
    // it back, so its code is the chain's result.
    return started.code;
}

/// Poll the console for up to `secs` seconds; true if a key was pressed.
const AbortReason = enum { timeout, key_pressed, no_console };

/// Returns timeout (proceed), key_pressed (user aborted) or no_console
/// (no way for the user to abort, so refuse). The last used to collapse into
/// "timeout" and silently green-light the generic loader; it now holds and
/// the caller can log the real reason instead of a false "key press".
fn abortWindow(bs: *uefi.tables.BootServices, secs: usize) AbortReason {
    const con = uefi.system_table.con_in orelse return .no_console;
    con.reset(false) catch {};
    var ticks: usize = secs * 10;
    while (ticks > 0) : (ticks -= 1) {
        if (con.readKeyStroke()) |_| return .key_pressed else |_| {}
        bs.stall(100_000) catch {};
    }
    return .timeout;
}
