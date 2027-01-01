// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const std = @import("std");
const uefi = std.os.uefi;
const PciIo = @import("../pci_io.zig").PciIo;
const sim_files = @import("files.zig");
const sim_pci_io = @import("pci_io.zig");

const Handle = uefi.Handle;
const Status = uefi.Status;
const BootServices = uefi.tables.BootServices;
const RuntimeServices = uefi.tables.RuntimeServices;
const SystemTable = uefi.tables.SystemTable;
const File = uefi.protocol.File;
const DevicePath = uefi.protocol.DevicePath;
const SimpleFileSystem = uefi.protocol.SimpleFileSystem;
const LoadedImage = uefi.protocol.LoadedImage;
const SimpleTextInput = uefi.protocol.SimpleTextInput;
const Guid = uefi.Guid;

const MAX_LOADS: usize = 32;
const MAX_VARS: usize = 16;
const allocator = std.heap.page_allocator;

pub const LoadAttempt = struct {
    path: [260]u8 = @splat(0),
    path_len: usize = 0,
};

var dummy_image: u8 = 0;
var dummy_gpu: u8 = 0;
var dummy_stick: u8 = 0;
var dummy_nvme: u8 = 0;
var dummy_loaded: u8 = 0;

var start_os_reached: bool = false;
var load_attempts: [MAX_LOADS]LoadAttempt = @splat(.{});
var load_len: usize = 0;
var windows_load: bool = false;
var installed: bool = false;

var boot_services: BootServices = undefined;
var runtime_services: RuntimeServices = undefined;
var system_table: SystemTable = undefined;
var con_in: SimpleTextInput = undefined;
// Injected keystrokes for the confirmation menu. Empty by default, so a
// scenario that seeds nothing behaves as "no key" (the menu holds). A
// scenario seeds ENTER/N/R to drive the menu's branch under test.
var key_queue: [8]uefi.protocol.SimpleTextInputEx.Key.Input = undefined;
var key_len: usize = 0;

/// Queue one keystroke for the next conReadKey calls (FIFO). unicode_char
/// 0x0d is ENTER; 'n'/'r' select the other menu branches.
pub fn seedKey(unicode_char: u16, scan_code: u16) void {
    if (key_len < key_queue.len) {
        key_queue[key_len] = .{ .scan_code = scan_code, .unicode_char = unicode_char };
        key_len += 1;
    }
}
var loaded_image: LoadedImage = undefined;
var stick_fs: SimpleFileSystem = undefined;
var nvme_fs: SimpleFileSystem = undefined;
var stick_dp: [64]u8 align(8) = @splat(0);
var nvme_dp: [64]u8 align(8) = @splat(0);
var image_dp: [96]u8 align(8) = @splat(0);
var gpu_dp: [64]u8 align(8) = @splat(0);

const Var = struct {
    used: bool = false,
    name: [32]u16 = @splat(0),
    guid: Guid = undefined,
    data: [4096]u8 = @splat(0),
    len: usize = 0,
};
var vars: [MAX_VARS]Var = @splat(.{});

var boot_order: [4]u8 = .{ 0x01, 0x00, 0x00, 0x00 };
var boot_current: [2]u8 = .{ 0x01, 0x00 };
var boot0000: [512]u8 = @splat(0);
var boot0000_len: usize = 0;
var boot0001: [512]u8 = @splat(0);
var boot0001_len: usize = 0;

pub fn reset() void {
    start_os_reached = false;
    load_len = 0;
    windows_load = false;
    vars = @splat(.{});
    installed = false;
}

pub fn markStartOsReached() void {
    start_os_reached = true;
}

pub fn startOsReached() bool {
    return start_os_reached;
}

pub fn loadImageAttempts() usize {
    return load_len;
}

pub fn sawWindowsLoadImage() bool {
    return windows_load;
}

pub fn gpuHandle() Handle {
    return @ptrCast(&dummy_gpu);
}

pub fn stickHandle() Handle {
    return @ptrCast(&dummy_stick);
}

pub fn nvmeHandle() Handle {
    return @ptrCast(&dummy_nvme);
}

pub fn imageHandle() Handle {
    return @ptrCast(&dummy_image);
}

pub fn locateHandleBuffer(search: uefi.tables.LocateSearch) ?[]Handle {
    const bs = uefi.system_table.boot_services orelse return null;
    return (bs.locateHandleBuffer(search) catch return null);
}

pub fn loadImage(boot_policy: bool, parent: Handle, source: BootServices.LoadImageSource) BootServices.LoadImageError!Handle {
    const bs = uefi.system_table.boot_services orelse return error.Unexpected;
    return bs.loadImage(boot_policy, parent, source);
}

pub fn startImage(image: Handle) BootServices.StartImageError!BootServices.ImageExitData {
    const bs = uefi.system_table.boot_services orelse return error.Unexpected;
    return bs.startImage(image);
}

pub fn install() void {
    buildDevicePaths();
    buildFirmwareOptions();
    initTables();
    uefi.system_table = &system_table;
    uefi.handle = imageHandle();
    seedVar(filesUtf16("BootOrder"), globalVarGuid(), boot_order[0..]);
    seedVar(filesUtf16("BootCurrent"), globalVarGuid(), boot_current[0..]);
    seedVar(filesUtf16("Boot0000"), globalVarGuid(), boot0000[0..boot0000_len]);
    seedVar(filesUtf16("Boot0001"), globalVarGuid(), boot0001[0..boot0001_len]);
    installed = true;
}

pub fn seedBootOrderWindowsFirst() void {
    // install() already seeds BootOrder as Boot0000 (Windows) then Boot0001 (USB).
}

fn filesUtf16(comptime ascii: []const u8) [*:0]const u16 {
    return sim_files.utf16(ascii);
}

fn globalVarGuid() Guid {
    return .{
        .time_low = 0x8be4df61,
        .time_mid = 0x93ca,
        .time_high_and_version = 0x11d2,
        .clock_seq_high_and_reserved = 0xaa,
        .clock_seq_low = 0x0d,
        .node = [_]u8{ 0x00, 0xe0, 0x98, 0x03, 0x2b, 0x8c },
    };
}

fn buildDevicePaths() void {
    writeHdPath(&nvme_dp, 1, 0x11111111);
    writeHdPath(&stick_dp, 2, 0x22222222);
    writeHdPath(&gpu_dp, 1, 0x11111111);
    writeImagePath();
}

fn writeHdPath(buf: *[64]u8, part: u32, sig: u32) void {
    @memset(buf, 0);
    // MEDIA/HD node, 42 bytes, then END.
    buf[0] = 0x04;
    buf[1] = 0x01;
    buf[2] = 42;
    buf[3] = 0;
    std.mem.writeInt(u32, buf[4..8], part, .little);
    std.mem.writeInt(u32, buf[24..28], sig, .little);
    buf[40] = 0x02; // GPT
    buf[41] = 0x02;
    buf[42] = 0x7f;
    buf[43] = 0xff;
    buf[44] = 4;
    buf[45] = 0;
}

fn writeImagePath() void {
    @memcpy(image_dp[0..42], stick_dp[0..42]);
    const path = "\\EFI\\BOOT\\BOOTX64.EFI";
    const file_len: u16 = @intCast(4 + (path.len + 1) * 2);
    image_dp[42] = 0x04;
    image_dp[43] = 0x04;
    image_dp[44] = @truncate(file_len);
    image_dp[45] = @truncate(file_len >> 8);
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        image_dp[46 + i * 2] = path[i];
        image_dp[47 + i * 2] = 0;
    }
    const end = 46 + (path.len + 1) * 2;
    image_dp[end] = 0x7f;
    image_dp[end + 1] = 0xff;
    image_dp[end + 2] = 4;
    image_dp[end + 3] = 0;
}

fn buildFirmwareOptions() void {
    boot0000_len = writeLoadOption(&boot0000, "Windows", &nvme_dp, "\\EFI\\Microsoft\\Boot\\bootmgfw.efi");
    boot0001_len = writeLoadOption(&boot0001, "USB", &stick_dp, "\\EFI\\BOOT\\BOOTX64.EFI");
}

fn writeLoadOption(out: *[512]u8, desc: []const u8, scope: *const [64]u8, path: []const u8) usize {
    @memset(out, 0);
    out[0] = 0x01; // LOAD_OPTION_ACTIVE
    var i: usize = 6;
    for (desc) |c| {
        out[i] = c;
        i += 2;
    }
    i += 2; // NUL
    const list_start = i;
    @memcpy(out[i..][0..42], scope[0..42]);
    i += 42;
    const file_len: u16 = @intCast(4 + (path.len + 1) * 2);
    out[i] = 0x04;
    out[i + 1] = 0x04;
    out[i + 2] = @truncate(file_len);
    out[i + 3] = @truncate(file_len >> 8);
    var p: usize = 0;
    while (p < path.len) : (p += 1) {
        out[i + 4 + p * 2] = path[p];
    }
    i += file_len;
    out[i] = 0x7f;
    out[i + 1] = 0xff;
    out[i + 2] = 4;
    i += 4;
    const list_len: u16 = @intCast(i - list_start);
    out[4] = @truncate(list_len);
    out[5] = @truncate(list_len >> 8);
    return i;
}

fn initTables() void {
    const hdr = uefi.tables.TableHeader{
        .signature = 0,
        .revision = 0,
        .header_size = 0,
        .crc32 = 0,
        .reserved = 0,
    };
    con_in = .{
        ._reset = conReset,
        ._read_key_stroke = conReadKey,
        .wait_for_key = undefined,
    };
    key_len = 0;
    loaded_image = .{
        .revision = 0x1000,
        .parent_handle = imageHandle(),
        .system_table = &system_table,
        .device_handle = stickHandle(),
        .file_path = @ptrCast(&image_dp),
        .reserved = undefined,
        .load_options_size = 0,
        .load_options = null,
        .image_base = undefined,
        .image_size = 0,
        .image_code_type = .loader_code,
        .image_data_type = .loader_data,
        ._unload = liUnload,
    };
    stick_fs = .{ .revision = 0x00010000, ._open_volume = openStickVolume };
    nvme_fs = .{ .revision = 0x00010000, ._open_volume = openNvmeVolume };

    boot_services = .{
        .hdr = hdr,
        .raiseTpl = raiseTpl,
        .restoreTpl = restoreTpl,
        ._allocatePages = allocatePages,
        ._freePages = freePages,
        ._getMemoryMap = getMemoryMap,
        ._allocatePool = allocatePool,
        ._freePool = freePool,
        ._createEvent = createEvent,
        ._setTimer = setTimer,
        ._waitForEvent = waitForEvent,
        ._signalEvent = signalEvent,
        ._closeEvent = closeEvent,
        ._checkEvent = checkEvent,
        ._installProtocolInterface = installProtocolInterface,
        ._reinstallProtocolInterface = reinstallProtocolInterface,
        ._uninstallProtocolInterface = uninstallProtocolInterface,
        ._handleProtocol = handleProtocol,
        ._reserved = undefined,
        ._registerProtocolNotify = registerProtocolNotify,
        ._locateHandle = locateHandle,
        ._locateDevicePath = locateDevicePath,
        ._installConfigurationTable = installConfigurationTable,
        ._loadImage = loadImageRaw,
        ._startImage = startImageRaw,
        ._exit = exitBs,
        ._unloadImage = unloadImage,
        ._exitBootServices = exitBootServices,
        ._getNextMonotonicCount = getNextMonotonicCount,
        ._stall = stall,
        ._setWatchdogTimer = setWatchdogTimer,
        ._connectController = connectController,
        ._disconnectController = disconnectController,
        ._openProtocol = openProtocol,
        ._closeProtocol = closeProtocol,
        ._openProtocolInformation = openProtocolInformation,
        ._protocolsPerHandle = protocolsPerHandle,
        ._locateHandleBuffer = locateHandleBufferRaw,
        ._locateProtocol = locateProtocol,
        ._installMultipleProtocolInterfaces = installMultipleProtocolInterfaces,
        ._uninstallMultipleProtocolInterfaces = uninstallMultipleProtocolInterfaces,
        ._calculateCrc32 = calculateCrc32,
        ._copyMem = copyMem,
        ._setMem = setMem,
        ._createEventEx = createEventEx,
    };

    runtime_services = .{
        .hdr = hdr,
        ._getTime = getTime,
        ._setTime = setTime,
        ._getWakeupTime = getWakeupTime,
        ._setWakeupTime = setWakeupTime,
        ._setVirtualAddressMap = setVirtualAddressMap,
        ._convertPointer = convertPointer,
        ._getVariable = getVariable,
        ._getNextVariableName = getNextVariableName,
        ._setVariable = setVariable,
        ._getNextHighMonotonicCount = getNextHighMonotonicCount,
        ._resetSystem = resetSystem,
        ._updateCapsule = updateCapsule,
        ._queryCapsuleCapabilities = queryCapsuleCapabilities,
        ._queryVariableInfo = queryVariableInfo,
    };

    system_table = .{
        .hdr = hdr,
        .firmware_vendor = undefined,
        .firmware_revision = 0,
        .console_in_handle = null,
        .con_in = &con_in,
        .console_out_handle = null,
        .con_out = null,
        .standard_error_handle = null,
        .std_err = null,
        .runtime_services = &runtime_services,
        .boot_services = &boot_services,
        .number_of_table_entries = 0,
        .configuration_table = undefined,
    };
}

fn conReset(_: *SimpleTextInput, _: bool) callconv(uefi.cc) Status {
    return .success;
}
fn conReadKey(_: *SimpleTextInput, out: *uefi.protocol.SimpleTextInputEx.Key.Input) callconv(uefi.cc) Status {
    if (key_len == 0) return .not_ready;
    out.* = key_queue[0];
    var i: usize = 1;
    while (i < key_len) : (i += 1) key_queue[i - 1] = key_queue[i];
    key_len -= 1;
    return .success;
}
fn liUnload(_: *LoadedImage, _: Handle) callconv(uefi.cc) Status {
    return .success;
}
fn openStickVolume(_: *const SimpleFileSystem, root: **File) callconv(uefi.cc) Status {
    root.* = sim_files.stickRoot();
    return .success;
}
fn openNvmeVolume(_: *const SimpleFileSystem, root: **File) callconv(uefi.cc) Status {
    root.* = sim_files.nvmeRoot();
    return .success;
}

fn raiseTpl(_: BootServices.TaskPriorityLevel) callconv(uefi.cc) BootServices.TaskPriorityLevel {
    return .application;
}
fn restoreTpl(_: BootServices.TaskPriorityLevel) callconv(uefi.cc) void {}
fn allocatePages(_: uefi.tables.AllocateType, _: uefi.tables.MemoryType, pages: usize, memory: *[*]align(4096) uefi.Page) callconv(uefi.cc) Status {
    const slice = allocator.alignedAlloc(uefi.Page, std.mem.Alignment.fromByteUnits(4096), pages) catch return .out_of_resources;
    memory.* = slice.ptr;
    return .success;
}
fn freePages(memory: [*]align(4096) uefi.Page, pages: usize) callconv(uefi.cc) Status {
    allocator.free(memory[0..pages]);
    return .success;
}
fn getMemoryMap(_: *usize, _: ?[*]align(@alignOf(uefi.tables.MemoryDescriptor)) u8, _: *uefi.tables.MemoryMapKey, _: *usize, _: *u32) callconv(uefi.cc) Status {
    return .unsupported;
}
fn allocatePool(_: uefi.tables.MemoryType, size: usize, buffer: *[*]align(8) u8) callconv(uefi.cc) Status {
    const slice = allocator.alignedAlloc(u8, .@"8", size) catch return .out_of_resources;
    buffer.* = slice.ptr;
    return .success;
}
fn freePool(buffer: [*]align(8) u8) callconv(uefi.cc) Status {
    // Size is unknown; leak in the sim process is acceptable for MVP-1.
    _ = buffer;
    return .success;
}
fn createEvent(_: u32, _: BootServices.TaskPriorityLevel, _: ?*const fn (uefi.Event, ?*anyopaque) callconv(uefi.cc) void, _: ?*anyopaque, _: *uefi.Event) callconv(uefi.cc) Status {
    return .unsupported;
}
fn setTimer(_: uefi.Event, _: uefi.tables.TimerDelay, _: u64) callconv(uefi.cc) Status {
    return .unsupported;
}
fn waitForEvent(_: usize, _: [*]const uefi.Event, _: *usize) callconv(uefi.cc) Status {
    return .unsupported;
}
fn signalEvent(_: uefi.Event) callconv(uefi.cc) Status {
    return .unsupported;
}
fn closeEvent(_: uefi.Event) callconv(uefi.cc) Status {
    return .unsupported;
}
fn checkEvent(_: uefi.Event) callconv(uefi.cc) Status {
    return .unsupported;
}
fn installProtocolInterface(_: Handle, _: *const Guid, _: uefi.tables.InterfaceType, _: *anyopaque) callconv(uefi.cc) Status {
    return .unsupported;
}
fn reinstallProtocolInterface(_: Handle, _: *const Guid, _: *anyopaque, _: *anyopaque) callconv(uefi.cc) Status {
    return .unsupported;
}
fn uninstallProtocolInterface(_: Handle, _: *const Guid, _: *anyopaque) callconv(uefi.cc) Status {
    return .unsupported;
}
fn handleProtocol(handle: Handle, guid: *const Guid, interface: *?*anyopaque) callconv(uefi.cc) Status {
    return openProtocol(handle, guid, interface, null, null, .get_protocol);
}
fn registerProtocolNotify(_: *const Guid, _: uefi.Event, _: *uefi.EventRegistration) callconv(uefi.cc) Status {
    return .unsupported;
}
fn locateHandle(_: uefi.tables.LocateSearchType, _: ?*const Guid, _: ?*const anyopaque, _: *usize, _: ?[*]Handle) callconv(uefi.cc) Status {
    return .unsupported;
}
fn locateDevicePath(_: *const Guid, _: **const DevicePath, _: *?Handle) callconv(uefi.cc) Status {
    return .not_found;
}
fn installConfigurationTable(_: *const Guid, _: ?*anyopaque) callconv(uefi.cc) Status {
    return .unsupported;
}

fn loadImageRaw(_: bool, _: Handle, device_path: ?*const DevicePath, _: ?[*]const u8, _: usize, image_handle: *Handle) callconv(uefi.cc) Status {
    const dp = device_path orelse return .invalid_parameter;
    var path_buf: [260]u8 = @splat(0);
    const path_len = filePathFromDevicePath(dp, &path_buf) orelse return .not_found;
    if (load_len < MAX_LOADS) {
        load_attempts[load_len].path_len = path_len;
        @memcpy(load_attempts[load_len].path[0..path_len], path_buf[0..path_len]);
        load_len += 1;
    }
    if (containsIgnoreCase(path_buf[0..path_len], "bootmgfw.efi")) windows_load = true;
    dummy_loaded +%= 1;
    image_handle.* = @ptrCast(&dummy_loaded);
    return .success;
}

fn startImageRaw(_: Handle, exit_data_size: ?*usize, _: ?*[*]u16) callconv(uefi.cc) Status {
    if (exit_data_size) |p| p.* = 0;
    return .success;
}
fn exitBs(_: Handle, _: Status, _: usize, _: ?[*]align(2) const u8) callconv(uefi.cc) Status {
    return .success;
}
fn unloadImage(_: Handle) callconv(uefi.cc) Status {
    return .success;
}
fn exitBootServices(_: Handle, _: uefi.tables.MemoryMapKey) callconv(uefi.cc) Status {
    return .unsupported;
}
fn getNextMonotonicCount(count: *u64) callconv(uefi.cc) Status {
    count.* = 1;
    return .success;
}
fn stall(_: usize) callconv(uefi.cc) Status {
    return .success;
}
fn setWatchdogTimer(_: usize, _: u64, _: usize, _: ?[*]const u16) callconv(uefi.cc) Status {
    return .success;
}
fn connectController(_: Handle, _: ?[*:null]?Handle, _: ?*const DevicePath, _: bool) callconv(uefi.cc) Status {
    return .success;
}
fn disconnectController(_: Handle, _: ?Handle, _: ?Handle) callconv(uefi.cc) Status {
    return .success;
}

fn openProtocol(handle: Handle, guid: *const Guid, interface: ?*?*anyopaque, _: ?Handle, _: ?Handle, _: uefi.tables.OpenProtocolAttributes) callconv(uefi.cc) Status {
    const out = interface orelse return .invalid_parameter;
    if (guid.eql(LoadedImage.guid) and handle == imageHandle()) {
        out.* = &loaded_image;
        return .success;
    }
    if (guid.eql(SimpleFileSystem.guid)) {
        if (handle == stickHandle()) {
            out.* = &stick_fs;
            return .success;
        }
        if (handle == nvmeHandle()) {
            out.* = &nvme_fs;
            return .success;
        }
    }
    if (guid.eql(DevicePath.guid)) {
        if (handle == stickHandle()) {
            out.* = @ptrCast(&stick_dp);
            return .success;
        }
        if (handle == nvmeHandle()) {
            out.* = @ptrCast(&nvme_dp);
            return .success;
        }
        if (handle == gpuHandle()) {
            out.* = @ptrCast(&gpu_dp);
            return .success;
        }
    }
    if (guid.eql(PciIo.guid) and handle == gpuHandle()) {
        out.* = sim_pci_io.instance();
        return .success;
    }
    return .unsupported;
}

fn closeProtocol(_: Handle, _: *const Guid, _: Handle, _: ?Handle) callconv(uefi.cc) Status {
    return .success;
}
fn openProtocolInformation(_: Handle, _: *const Guid, entry_buffer: *[*]uefi.tables.ProtocolInformationEntry, entry_count: *usize) callconv(uefi.cc) Status {
    entry_count.* = 0;
    entry_buffer.* = undefined;
    return .success;
}
fn protocolsPerHandle(handle: Handle, protocol_buffer: *[*]*const Guid, protocol_buffer_count: *usize) callconv(uefi.cc) Status {
    const slice = allocator.alignedAlloc(*const Guid, .@"8", 2) catch return .out_of_resources;
    if (handle == gpuHandle()) {
        slice[0] = &PciIo.guid;
        slice[1] = &DevicePath.guid;
        protocol_buffer_count.* = 2;
    } else if (handle == stickHandle() or handle == nvmeHandle()) {
        slice[0] = &SimpleFileSystem.guid;
        slice[1] = &DevicePath.guid;
        protocol_buffer_count.* = 2;
    } else {
        slice[0] = &LoadedImage.guid;
        protocol_buffer_count.* = 1;
    }
    protocol_buffer.* = slice.ptr;
    return .success;
}

fn locateHandleBufferRaw(search_type: uefi.tables.LocateSearchType, protocol: ?*const Guid, _: ?*const anyopaque, num_handles: *usize, buffer: *[*]Handle) callconv(uefi.cc) Status {
    if (search_type != .by_protocol) return .unsupported;
    const guid = protocol orelse return .invalid_parameter;
    var tmp: [4]Handle = undefined;
    var n: usize = 0;
    if (guid.eql(SimpleFileSystem.guid)) {
        tmp[0] = nvmeHandle();
        tmp[1] = stickHandle();
        n = 2;
    } else if (guid.eql(PciIo.guid)) {
        tmp[0] = gpuHandle();
        n = 1;
    } else if (guid.eql(uefi.protocol.GraphicsOutput.guid)) {
        n = 0;
    } else {
        return .not_found;
    }
    if (n == 0) return .not_found;
    const slice = allocator.alignedAlloc(Handle, .@"8", n) catch return .out_of_resources;
    @memcpy(slice, tmp[0..n]);
    num_handles.* = n;
    buffer.* = slice.ptr;
    return .success;
}

fn locateProtocol(_: *const Guid, _: ?uefi.EventRegistration, _: *?*const anyopaque) callconv(uefi.cc) Status {
    return .not_found;
}
fn installMultipleProtocolInterfaces(_: *?Handle, ...) callconv(uefi.cc) Status {
    return .unsupported;
}
fn uninstallMultipleProtocolInterfaces(_: Handle, ...) callconv(uefi.cc) Status {
    return .unsupported;
}
fn calculateCrc32(_: [*]const u8, _: usize, out: *u32) callconv(uefi.cc) Status {
    out.* = 0;
    return .success;
}
fn copyMem(dest: [*]u8, src: [*]const u8, len: usize) callconv(uefi.cc) void {
    @memcpy(dest[0..len], src[0..len]);
}
fn setMem(buffer: [*]u8, size: usize, value: u8) callconv(uefi.cc) void {
    @memset(buffer[0..size], value);
}
fn createEventEx(_: u32, _: usize, _: uefi.tables.EventNotify, _: *const anyopaque, _: *const Guid, _: *uefi.Event) callconv(uefi.cc) Status {
    return .unsupported;
}

fn getTime(_: *uefi.Time, _: ?*uefi.TimeCapabilities) callconv(uefi.cc) Status {
    return .unsupported;
}
fn setTime(_: *const uefi.Time) callconv(uefi.cc) Status {
    return .unsupported;
}
fn getWakeupTime(_: *bool, _: *bool, _: *uefi.Time) callconv(uefi.cc) Status {
    return .unsupported;
}
fn setWakeupTime(_: bool, _: ?*const uefi.Time) callconv(uefi.cc) Status {
    return .unsupported;
}
fn setVirtualAddressMap(_: usize, _: usize, _: u32, _: [*]align(@alignOf(uefi.tables.MemoryDescriptor)) u8) callconv(uefi.cc) Status {
    return .unsupported;
}
fn convertPointer(_: RuntimeServices.DebugDisposition, _: *?*anyopaque) callconv(uefi.cc) Status {
    return .unsupported;
}

fn seedVar(name: [*:0]const u16, guid: Guid, data: []const u8) void {
    var i: usize = 0;
    while (i < MAX_VARS) : (i += 1) {
        if (vars[i].used) continue;
        vars[i].used = true;
        vars[i].guid = guid;
        var n: usize = 0;
        while (name[n] != 0 and n + 1 < vars[i].name.len) : (n += 1) vars[i].name[n] = name[n];
        vars[i].name[n] = 0;
        const len = @min(data.len, vars[i].data.len);
        @memcpy(vars[i].data[0..len], data[0..len]);
        vars[i].len = len;
        return;
    }
}

fn findVar(name: [*:0]const u16, guid: *const Guid) ?*Var {
    var i: usize = 0;
    while (i < MAX_VARS) : (i += 1) {
        if (!vars[i].used) continue;
        if (!vars[i].guid.eql(guid.*)) continue;
        var n: usize = 0;
        while (name[n] != 0 and vars[i].name[n] != 0) : (n += 1) {
            if (name[n] != vars[i].name[n]) break;
        } else {
            if (name[n] == 0 and vars[i].name[n] == 0) return &vars[i];
        }
    }
    return null;
}

fn getVariable(name: [*:0]const u16, guid: *const Guid, attributes: ?*RuntimeServices.VariableAttributes, data_size: *usize, data: ?*anyopaque) callconv(uefi.cc) Status {
    const v = findVar(name, guid) orelse return .not_found;
    if (attributes) |a| a.* = .{ .bootservice_access = true, .runtime_access = true };
    if (data == null or data_size.* < v.len) {
        data_size.* = v.len;
        return .buffer_too_small;
    }
    const out: [*]u8 = @ptrCast(data.?);
    @memcpy(out[0..v.len], v.data[0..v.len]);
    data_size.* = v.len;
    return .success;
}

fn setVariable(name: [*:0]const u16, guid: *const Guid, _: RuntimeServices.VariableAttributes, data_size: usize, data: [*]const u8) callconv(uefi.cc) Status {
    if (findVar(name, guid)) |v| {
        const len = @min(data_size, v.data.len);
        @memcpy(v.data[0..len], data[0..len]);
        v.len = len;
        return .success;
    }
    var tmp: [64]u8 = undefined;
    const len = @min(data_size, tmp.len);
    @memcpy(tmp[0..len], data[0..len]);
    seedVar(name, guid.*, tmp[0..len]);
    return .success;
}

fn getNextVariableName(_: *usize, _: ?[*:0]const u16, _: *Guid) callconv(uefi.cc) Status {
    return .not_found;
}
fn getNextHighMonotonicCount(high: *u32) callconv(uefi.cc) Status {
    high.* = 0;
    return .success;
}
fn resetSystem(_: uefi.tables.ResetType, _: Status, _: usize, _: ?[*]const u16) callconv(uefi.cc) noreturn {
    while (true) {}
}
fn updateCapsule(_: [*]*const uefi.tables.CapsuleHeader, _: usize, _: uefi.tables.PhysicalAddress) callconv(uefi.cc) Status {
    return .unsupported;
}
fn queryCapsuleCapabilities(_: [*]*const uefi.tables.CapsuleHeader, _: usize, _: *usize, _: *uefi.tables.ResetType) callconv(uefi.cc) Status {
    return .unsupported;
}
fn queryVariableInfo(_: RuntimeServices.VariableAttributes, _: *u64, _: *u64, _: *u64) callconv(uefi.cc) Status {
    return .unsupported;
}

fn filePathFromDevicePath(dp: *const DevicePath, out: *[260]u8) ?usize {
    const bytes: [*]const u8 = @ptrCast(dp);
    var off: usize = 0;
    while (off + 4 <= 1024) {
        const len = @as(usize, bytes[off + 2]) | (@as(usize, bytes[off + 3]) << 8);
        if (len < 4) return null;
        if (bytes[off] == 0x7f) return null;
        if (bytes[off] == 0x04 and bytes[off + 1] == 0x04) {
            var n: usize = 0;
            var p: usize = off + 4;
            while (p + 1 < off + len and n + 1 < out.len) : (p += 2) {
                const c = bytes[p];
                if (c == 0 and bytes[p + 1] == 0) break;
                out[n] = c;
                n += 1;
            }
            return n;
        }
        off += len;
    }
    return null;
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        var j: usize = 0;
        while (j < needle.len) : (j += 1) {
            const a = asciiLower(hay[i + j]);
            const b = asciiLower(needle[j]);
            if (a != b) break;
        } else return true;
    }
    return false;
}

fn asciiLower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}
