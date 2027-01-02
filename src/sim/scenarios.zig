// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const std = @import("std");
const console = @import("../console.zig");
const pci = @import("../pci.zig");
const tx = @import("../tx.zig");
const tx_booter = @import("../tx_booter.zig");
const tx_core = @import("../tx_core.zig");
const tx_detach = @import("../tx_detach.zig");
const tx_fwsec = @import("../tx_fwsec.zig");
const reg = @import("../reg.zig");
const chain = @import("../chain.zig");
const mock_gpu = @import("../mock_gpu.zig");
const family = @import("../family.zig");
const tensor_profile = @import("../tensor_profile.zig");
const dry_run = @import("../dry_run.zig");
const sample = @import("../sample.zig");
const safety = @import("../safety.zig");
const assets = @import("../assets.zig");
const manifest = @import("../manifest.zig");
const cardlist = @import("../cardlist.zig");
const files = @import("../files.zig");
const sim_console = @import("console.zig");
const sim_files = @import("files.zig");
const sim_pci_io = @import("pci_io.zig");
const sim_bs = @import("bs.zig");
const manifest_gen = @import("manifest_gen.zig");

pub const Report = struct {
    scenario: []const u8,
    stick_files: usize,
    gpu_id: []const u8,
    gpu_family: []const u8,
    log: []const u8,
    writes: usize,
    chain_reached: bool,
    chain_attempts: usize,
    ok: bool,
    fail_reason: []const u8,
};

const Asset = struct {
    path: []const u8,
    bytes: []const u8,
};

var fwimage_blob: [320 * 1024]u8 = undefined;
var small_blobs: [6][64]u8 = undefined;
var manifest_buf: [2048]u8 = undefined;
var fail_buf: [192]u8 = undefined;
// tu10x BTL1 bundle: 72-byte header + 59136-byte image + 16-byte signature.
var booter_blob: [72 + 59136 + 16]u8 = undefined;
var boot_desc_blob: [76]u8 = undefined;
var fwsec_img: [512]u8 = undefined;
var fwsec_boot: [512]u8 = undefined;
var fwsec_desc: [96]u8 = undefined;
var fwsec_sig: [384]u8 = undefined;
var fwsec_bl: [768]u8 = undefined;

const gsp_gate_text =
    \\nv-uefi-unlocker Turing GSP gate
    \\time: 2026-12-31T22:01:45.9526002+00:00
    \\host: DESKTOP-4K2PEV
    \\family: tu10x
    \\gate: skipped
    \\fw-source: route=badge driver=05/19/2026, 32.0.16.1047 provenance=badge-pin-waived
    \\adapters:
    \\  0001 NVIDIA GeForce RTX 2060 EnableGpuFirmware=
    \\
;

const nvuu_json =
    \\{
    \\    "markers":  [],
    \\    "fw_source":  {
    \\                      "driver":  "05/19/2026, 32.0.16.1047",
    \\                      "route":  "badge"
    \\                  },
    \\    "maker":  "make-usbroot.ps1",
    \\    "families":  "tu10x",
    \\    "project":  "nv-uefi-unlocker"
    \\}
    \\
;

pub fn run(name: []const u8) !Report {
    if (eql(name, "tu104-dryrun-m1")) return runTu104DryrunM1();
    if (eql(name, "tu104-tensor-report")) return runTu104TensorReport();
    if (eql(name, "tu104-tensor-quadro-dryrun")) return runTu104TensorQuadroDryrun();
    if (eql(name, "tu104-fwsec-dryrun")) return runTu104FwsecDryrun();
    return .{
        .scenario = name,
        .stick_files = 0,
        .gpu_id = "none",
        .gpu_family = "none",
        .log = "",
        .writes = 0,
        .chain_reached = false,
        .chain_attempts = 0,
        .ok = false,
        .fail_reason = "unknown scenario name",
    };
}

// Read-only proof of the speed-select (cores + tensor) report over a mock
// seeded from the real TU104 cold-state read. No dry-run, no tx.run: mock
// stays active so report_selectors reads the seeded BAR, and a simulated
// full-rate unlock is written straight to the mock so the verdict flips.
fn runTu104TensorReport() !Report {
    sim_console.reset();
    sim_files.reset();
    sim_pci_io.reset();
    sim_bs.reset();
    sim_bs.install();

    sim_files.seedStick("\\mock-gpu.txt", "10de:1e89:tu10x\n");

    console.printLine("Scorpions CUDA");
    console.printLine("TENSOR-REPORT sim: read-only selector decode over a seeded TU104");

    mock_gpu.load();
    mock_gpu.seedRegisters();

    var gpus: [8]pci.Gpu = undefined;
    const n = pci.findDisplays(&gpus);
    if (n == 0) return failReport("tu104-tensor-report", "GPU discovery returned no synthetic TU104 card");
    // Keep mock_gpu.active = true so read32Raw/write32 hit the seeded mock BAR.
    const gpu = tx_core.TxGpu.fromGpu(gpus[0]);

    console.printLine("TENSOR-REPORT: cold (stock) state");
    tx_booter.report_selectors(gpu, "tu10x");

    // Simulate a successful unlock landing: every selector full rate, READOUT 0.
    gpu.write32(reg.TU10X_FEAT_SS0, 0x8888_8888);
    gpu.write32(reg.TU10X_FEAT_SS1, 0x0000_0008);
    gpu.write32(reg.TU10X_FEAT_READOUT, 0x0000_0000);
    console.printLine("TENSOR-REPORT: after a simulated full-rate unlock");
    tx_booter.report_selectors(gpu, "tu10x");

    console.flushToStick();
    const log = sim_console.captured();

    if (std.mem.indexOf(u8, log, "TENSOR: READOUT=0x400080 nonzero") == null)
        return failReport("tu104-tensor-report", "cold report did not show the seeded throttled READOUT (0x400080)");
    if (std.mem.indexOf(u8, log, "every SM unit at full rate (cores + tensor unlocked)") == null)
        return failReport("tu104-tensor-report", "post-unlock report did not show the cores+tensor unlocked verdict");

    return .{
        .scenario = "tu104-tensor-report",
        .stick_files = sim_files.stickFileCount(),
        .gpu_id = "10de:1e89",
        .gpu_family = "tu10x",
        .log = log,
        .writes = sim_pci_io.writeCount(),
        .chain_reached = false,
        .chain_attempts = 0,
        .ok = true,
        .fail_reason = "",
    };
}

fn runTu104DryrunM1() !Report {
    sim_console.reset();
    sim_files.reset();
    sim_pci_io.reset();
    sim_bs.reset();
    sim_bs.install();

    fillAssetBytes();
    const assets_m1 = [_]Asset{
        .{ .path = "\\booter_load_tu10x.bin", .bytes = small_blobs[0][0..] },
        .{ .path = "\\fwimage_tu10x.bin", .bytes = fwimage_blob[0..] },
        .{ .path = "\\fwsignature_tu10x.bin", .bytes = small_blobs[1][0..] },
        .{ .path = "\\gsp_boot_desc_tu10x.bin", .bytes = small_blobs[2][0..] },
        .{ .path = "\\gsp_boot_tu10x.bin", .bytes = small_blobs[3][0..] },
        .{ .path = "\\sec2_bl_tu10x.bin", .bytes = small_blobs[4][0..] },
        .{ .path = "\\v67-tu10x-four-plm.bin", .bytes = small_blobs[5][0..] },
    };
    var man_assets: [7]manifest_gen.Asset = undefined;
    for (assets_m1, 0..) |a, i| man_assets[i] = .{ .path = a.path, .bytes = a.bytes };
    const manifest_text = manifest_gen.writeManifest(&manifest_buf, &man_assets) orelse {
        return failReport("tu104-dryrun-m1", "manifest_gen could not format the 7-entry manifest");
    };

    sim_files.seedStick("\\dry-run.txt", "");
    sim_files.seedStick("\\arm-m1-detach.txt", "");
    sim_files.seedStick("\\tx-tested-cards.txt", "10de:1e89\n");
    sim_files.seedStick("\\nvuu-stick.json", nvuu_json);
    sim_files.seedStick("\\gsp-gate.txt", gsp_gate_text);
    sim_files.seedStick("\\manifest.sha256", manifest_text);
    sim_files.seedStick("\\mock-gpu.txt", "10de:1e89:tu10x\n");
    for (assets_m1) |a| sim_files.seedStick(a.path, a.bytes);
    sim_files.seedNvme("\\EFI\\Microsoft\\Boot\\bootmgfw.efi", "MZ-fake-windows-loader");
    sim_bs.seedBootOrderWindowsFirst();

    console.printLine("Scorpions CUDA");
    console.printLine("GPL-2.0-only. Credit: physicsdolphin/nv-uefi-unlocker");
    console.printLine("LOG: boot captured in this file - \\scorpions-cuda.log on the boot volume");

    mock_gpu.load();
    mock_gpu.seedRegisters();

    var gpus: [8]pci.Gpu = undefined;
    const n = pci.findDisplays(&gpus);
    if (n == 0) {
        console.printLine("No NVIDIA display adapter found");
    } else {
        // Discovery and SAMPLE-register seeding used mock_gpu.active. The M1
        // dry-run path lives in tx_detach's real protocol body, which the
        // mock-GPU short-circuit skips. Drop the flag after discovery so
        // dry-run intercepts PciIo writes and the sim BAR/config backends
        // serve the seeded TU104 state. Wrappers still prefer dry-run over
        // any remaining mock path.
        mock_gpu.active = false;
        // The confirmation menu now blocks for a real choice. Seed ENTER so
        // this dry-run scenario takes the .run branch and the M1 gated writes
        // are still exercised. Scenarios for the N/R branches seed those keys.
        sim_bs.seedKey(0x0d, 0);
        _ = tx.run(gpus[0..n]);
    }

    console.printLine("Starting the operating system");
    _ = chain.startOs();
    console.flushToStick();

    const log = sim_console.captured();
    const stick_n = sim_files.stickFileCount();
    const writes = sim_pci_io.writeCount();
    const chain_reached = sim_bs.startOsReached();
    const attempts = sim_bs.loadImageAttempts();

    if (n == 0) return failReport("tu104-dryrun-m1", "GPU discovery returned no synthetic TU104 card");
    if (gpus[0].device_id != 0x1e89) return failReport("tu104-dryrun-m1", "discovered device id is not 1e89");
    const fam = family.of(gpus[0].device_id) orelse return failReport("tu104-dryrun-m1", "device id 1e89 has no family mapping");
    if (!eql(fam, "tu10x")) return failReport("tu104-dryrun-m1", "device id 1e89 did not map to family tu10x");

    if (std.mem.indexOf(u8, log, "MANIFEST: 7 entries cached from \\manifest.sha256") == null) {
        return failReport("tu104-dryrun-m1", "console log is missing MANIFEST: 7 entries cached from \\manifest.sha256");
    }
    if (std.mem.indexOf(u8, log, "SAFETY: hash check failed for") != null) {
        return failReport("tu104-dryrun-m1", "console log contains SAFETY: hash check failed for");
    }
    if (std.mem.indexOf(u8, log, "TX: PHASE: SAMPLE") == null) {
        return failReport("tu104-dryrun-m1", "console log is missing TX: PHASE: SAMPLE");
    }
    if (countNeedle(log, "DRY: would") < 3) {
        return failReport("tu104-dryrun-m1", "console log has fewer than 3 DRY: would lines from M1 gated writes");
    }
    if (std.mem.indexOf(u8, log, "Starting the operating system") == null) {
        return failReport("tu104-dryrun-m1", "console log is missing Starting the operating system");
    }
    if (!chain_reached) {
        return failReport("tu104-dryrun-m1", "chain.startOs was not reached");
    }
    if (!sim_bs.sawWindowsLoadImage()) {
        return failReport("tu104-dryrun-m1", "chain.startOs recorded no bs.loadImage attempt on a Windows loader path");
    }

    return .{
        .scenario = "tu104-dryrun-m1",
        .stick_files = stick_n,
        .gpu_id = "10de:1e89",
        .gpu_family = "tu10x",
        .log = log,
        .writes = writes,
        .chain_reached = chain_reached,
        .chain_attempts = attempts,
        .ok = true,
        .fail_reason = "",
    };
}

// Direct-call proof of the M2-tensor host apply (shape B) under dry-run,
// on a mock TU104 seeded from the real cold-state read. Running the full
// M3 booter stage in sim segfaults inside radix_build's DMA allocation
// (a separate sim-harness gap unrelated to this feature), so this scenario
// skips tx.run and exercises apply_host_selectors with profile=quadro the
// same way tu104-tensor-report exercises report_selectors. The PLM is
// forced open to match a successful signed-payload landing, dry_run is
// activated manually, and the mock stays active so write_selector's
// value-before-write read sees the seeded cold selectors.
fn runTu104TensorQuadroDryrun() !Report {
    sim_console.reset();
    sim_files.reset();
    sim_pci_io.reset();
    sim_bs.reset();
    sim_bs.install();

    sim_files.seedStick("\\mock-gpu.txt", "10de:1e89:tu10x\n");
    sim_files.seedStick("\\arm-m2-tensor.txt", "quadro\n");

    console.printLine("Scorpions CUDA");
    console.printLine("TENSOR-QUADRO-DRYRUN sim: direct apply_host_selectors over seeded TU104");

    mock_gpu.load();
    mock_gpu.seedRegisters();
    // Simulate a successful booter payload landing: PLM open. Cold seed is
    // 0xffffff8f; without this override apply_host_selectors refuses the write.
    seedMock32(reg.TU10X_FEAT_PLM, 0xffff_ffff);

    var gpus: [8]pci.Gpu = undefined;
    const n = pci.findDisplays(&gpus);
    if (n == 0) return failReport("tu104-tensor-quadro-dryrun", "GPU discovery returned no synthetic TU104 card");
    const gpu = tx_core.TxGpu.fromGpu(gpus[0]);

    // Arm dry-run so the selector writes are intercepted; keep mock_gpu.active
    // so write_selector's pre-write read still sees the seeded cold values.
    dry_run.active = true;
    defer dry_run.active = false;

    const profile = tensor_profile.parse(files_utf16("\\arm-m2-tensor.txt"));
    tensor_profile.report(profile);
    const outcome = tx_booter.apply_host_selectors(gpu, "tu10x", profile);
    _ = outcome; // .ran under dry-run (write_selector short-circuits the readback)

    console.flushToStick();
    const log = sim_console.captured();
    const writes = sim_pci_io.writeCount();

    if (std.mem.indexOf(u8, log, "SAFETY: arm-m2-tensor.txt present - profile quadro") == null) {
        return failReport("tu104-tensor-quadro-dryrun", "console log is missing SAFETY: arm-m2-tensor.txt present - profile quadro");
    }
    if (std.mem.indexOf(u8, log, "TENSOR: host apply (shape B) profile=quadro") == null) {
        return failReport("tu104-tensor-quadro-dryrun", "console log is missing TENSOR: host apply (shape B) profile=quadro");
    }
    if (std.mem.indexOf(u8, log, "DRY: would write BAR0[0x409664] = 0x3900888") == null) {
        return failReport("tu104-tensor-quadro-dryrun", "console log is missing DRY write of SS0 0x409664 = 0x03900888");
    }
    if (std.mem.indexOf(u8, log, "DRY: would write BAR0[0x40966c] = 0x8") == null) {
        return failReport("tu104-tensor-quadro-dryrun", "console log is missing DRY write of SS1 0x40966c = 0x00000008");
    }
    if (writes != 0) {
        return failReport("tu104-tensor-quadro-dryrun", "sim_pci_io recorded a raw BAR/cfg write under dry-run");
    }

    return .{
        .scenario = "tu104-tensor-quadro-dryrun",
        .stick_files = sim_files.stickFileCount(),
        .gpu_id = "10de:1e89",
        .gpu_family = "tu10x",
        .log = log,
        .writes = writes,
        .chain_reached = false,
        .chain_attempts = 0,
        .ok = true,
        .fail_reason = "",
    };
}

// Gated direct-call of Turing M2 FWSEC under dry-run. tx.run is skipped
// because sim discovery hands the card sim_pci_io, whose DMA function
// pointers are undefined; fwsec_ignite_tu10x allocates through gpu.pci.
fn runTu104FwsecDryrun() !Report {
    sim_console.reset();
    sim_files.reset();
    sim_pci_io.reset();
    sim_bs.reset();
    sim_bs.install();

    fillAssetBytes();
    fillFwsecDummyAssets();
    const fwsec_assets = [_]Asset{
        .{ .path = "\\booter_load_tu10x.bin", .bytes = small_blobs[0][0..] },
        .{ .path = "\\fwimage_tu10x.bin", .bytes = fwsec_img[0..] },
        .{ .path = "\\fwsignature_tu10x.bin", .bytes = fwsec_sig[0..] },
        .{ .path = "\\gsp_boot_desc_tu10x.bin", .bytes = fwsec_desc[0..] },
        .{ .path = "\\gsp_boot_tu10x.bin", .bytes = fwsec_boot[0..] },
        .{ .path = "\\sec2_bl_tu10x.bin", .bytes = fwsec_bl[0..] },
        .{ .path = "\\v67-tu10x-four-plm.bin", .bytes = small_blobs[5][0..] },
    };
    var man_assets: [7]manifest_gen.Asset = undefined;
    for (fwsec_assets, 0..) |a, i| man_assets[i] = .{ .path = a.path, .bytes = a.bytes };
    const manifest_text = manifest_gen.writeManifest(&manifest_buf, &man_assets) orelse {
        return failReport("tu104-fwsec-dryrun", "manifest_gen could not format the 7-entry manifest");
    };

    sim_files.seedStick("\\mock-gpu.txt", "10de:1e89:tu10x\n");
    sim_files.seedStick("\\dry-run.txt", "");
    sim_files.seedStick("\\arm-m1-detach.txt", "");
    sim_files.seedStick("\\arm-m2-fwsec.txt", "");
    sim_files.seedStick("\\tx-tested-cards.txt", "10de:1e89\n");
    sim_files.seedStick("\\manifest.sha256", manifest_text);
    for (fwsec_assets) |a| sim_files.seedStick(a.path, a.bytes);

    console.printLine("Scorpions CUDA");
    console.printLine("FWSEC-DRYRUN sim: gated Turing FWSEC fire over seeded TU104");

    mock_gpu.load();
    mock_gpu.seedRegisters();
    dry_run.load();
    manifest.load(files.utf16("\\manifest.sha256"));
    cardlist.load(files.utf16("\\tx-tested-cards.txt"));

    var gpus: [8]pci.Gpu = undefined;
    const n = pci.findDisplays(&gpus);
    if (n == 0) return failReport("tu104-fwsec-dryrun", "GPU discovery returned no synthetic TU104 card");
    // bind to mock pci_io so DMA stubs are defined; sim_pci_io leaves them undefined.
    gpus[0].pci = &mock_gpu.mock_pci_io;

    const m1 = sample.readOnly(gpus[0]);
    const hold = safety.reportState(gpus[0], m1.boot0 orelse 0);
    if (hold == .hold) return failReport("tu104-fwsec-dryrun", "safety held");
    if (!assets.present("tu10x")) return failReport("tu104-fwsec-dryrun", "family assets missing or hash check failed");
    sim_bs.seedKey(0x0d, 0);
    const ch = safety.confirmMenu(safety.armState());
    if (ch != .run) return failReport("tu104-fwsec-dryrun", "menu did not proceed");
    const detach_out = tx_detach.stage(gpus[0], true);
    if (detach_out != .ran) return failReport("tu104-fwsec-dryrun", "tx_detach did not run");
    const fwsec_out = tx_fwsec.stage(gpus[0], true, "tu10x");

    console.flushToStick();
    const log = sim_console.captured();
    const writes = sim_pci_io.writeCount();

    if (fwsec_out != .ran) return failReport("tu104-fwsec-dryrun", "tx_fwsec outcome is not .ran");
    if (std.mem.indexOf(u8, log, "SAFETY: arm-m2-fwsec.txt present") == null) {
        return failReport("tu104-fwsec-dryrun", "console log is missing SAFETY: arm-m2-fwsec.txt present");
    }
    if (std.mem.indexOf(u8, log, "DRY: would write BAR0[0x") == null) {
        return failReport("tu104-fwsec-dryrun", "console log is missing a DRY: would write BAR0 portal-load line");
    }
    if (writes != 0) {
        return failReport("tu104-fwsec-dryrun", "sim_pci_io recorded a raw BAR/cfg write under dry-run");
    }
    if (std.mem.indexOf(u8, log, "PROM parse found no FWSEC") != null) {
        return failReport("tu104-fwsec-dryrun", "console log contains PROM parse found no FWSEC");
    }
    if (std.mem.indexOf(u8, log, "ENodev") != null) {
        return failReport("tu104-fwsec-dryrun", "console log contains ENodev");
    }
    if (std.mem.indexOf(u8, log, "ERange") != null) {
        return failReport("tu104-fwsec-dryrun", "console log contains ERange");
    }
    if (std.mem.indexOf(u8, log, "MOCK: FWSEC WPR2 published") == null) {
        return failReport("tu104-fwsec-dryrun", "console log is missing MOCK: FWSEC WPR2 published");
    }
    if (std.mem.indexOf(u8, log, "fwsec ok (WPR2 verified)") == null) {
        return failReport("tu104-fwsec-dryrun", "console log is missing fwsec ok (WPR2 verified)");
    }

    return .{
        .scenario = "tu104-fwsec-dryrun",
        .stick_files = sim_files.stickFileCount(),
        .gpu_id = "10de:1e89",
        .gpu_family = "tu10x",
        .log = log,
        .writes = writes,
        .chain_reached = false,
        .chain_attempts = 0,
        .ok = true,
        .fail_reason = "",
    };
}

// UTF-16 path literal helper - tensor_profile.parse takes a null-terminated
// UTF-16 path like files.existsOnBoot does. The sim's files.existsOnBoot
// reads ASCII-converted names, so a static UTF-16 constant is enough.
fn files_utf16(comptime path: []const u8) [*:0]const u16 {
    return std.unicode.utf8ToUtf16LeStringLiteral(path);
}

fn failReport(scenario: []const u8, reason: []const u8) Report {
    const log = sim_console.captured();
    const n = @min(reason.len, fail_buf.len);
    @memcpy(fail_buf[0..n], reason[0..n]);
    return .{
        .scenario = scenario,
        .stick_files = sim_files.stickFileCount(),
        .gpu_id = "10de:1e89",
        .gpu_family = "tu10x",
        .log = log,
        .writes = sim_pci_io.writeCount(),
        .chain_reached = sim_bs.startOsReached(),
        .chain_attempts = sim_bs.loadImageAttempts(),
        .ok = false,
        .fail_reason = fail_buf[0..n],
    };
}

fn fillAssetBytes() void {
    const tags = [_][]const u8{
        "sim-booter-load-tu10x",
        "sim-fwsignature-tu10x",
        "sim-gsp-boot-desc-tu10x",
        "sim-gsp-boot-tu10x",
        "sim-sec2-bl-tu10x",
        "sim-v67-tu10x-four-plm",
    };
    for (tags, 0..) |tag, i| {
        @memset(small_blobs[i][0..], 0);
        const n = @min(tag.len, small_blobs[i].len);
        @memcpy(small_blobs[i][0..n], tag[0..n]);
    }
    var i: usize = 0;
    while (i < fwimage_blob.len) : (i += 1) {
        fwimage_blob[i] = @truncate(i *% 131 +% 17);
    }
    const prefix = "sim-fwimage-tu10x-streaming-sha256";
    @memcpy(fwimage_blob[0..prefix.len], prefix);
}

fn fillDummy(buf: []u8, tag: []const u8) void {
    @memset(buf, 0);
    const n = @min(tag.len, buf.len);
    @memcpy(buf[0..n], tag[0..n]);
    if (buf[0] == 0) buf[0] = 1;
}

fn fillFwsecDummyAssets() void {
    fillDummy(fwsec_img[0..], "sim-fwimage-tu10x-fwsec");
    fillDummy(fwsec_boot[0..], "sim-gsp-boot-tu10x-fwsec");
    fillDummy(fwsec_desc[0..], "sim-gsp-boot-desc-tu10x");
    fillDummy(fwsec_sig[0..], "sim-fwsignature-tu10x");
    fillDummy(fwsec_bl[0..], "sim-sec2-bl-tu10x-fwsec");
}

fn put32(buf: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, buf[off..][0..4], v, .little);
}

fn fillTu10xBooter() void {
    @memset(booter_blob[0..], 0);
    put32(booter_blob[0..], 0, 0x314C_5442);
    put32(booter_blob[0..], 4, 1);
    // Header words at 8 + i*4, matching load_booter's tu10x pins.
    put32(booter_blob[0..], 8 + 0 * 4, 0); // imem_ns_off
    put32(booter_blob[0..], 8 + 1 * 4, 256); // imem_ns_size
    put32(booter_blob[0..], 8 + 2 * 4, 34560); // data_off
    put32(booter_blob[0..], 8 + 3 * 4, 24576); // data_size (59136-34560)
    put32(booter_blob[0..], 8 + 5 * 4, 256); // app_code_off
    put32(booter_blob[0..], 8 + 6 * 4, 256); // app_code_size
    put32(booter_blob[0..], 8 + 9 * 4, 34560); // patch_loc
    put32(booter_blob[0..], 8 + 10 * 4, 0xd); // ucode_id
    put32(booter_blob[0..], 8 + 11 * 4, 1); // engine_id
    put32(booter_blob[0..], 8 + 12 * 4, 1); // num_sigs
    put32(booter_blob[0..], 8 + 13 * 4, 16); // header_total
    put32(booter_blob[0..], 8 + 14 * 4, 59136); // image_size
    put32(booter_blob[0..], 8 + 15 * 4, 16); // sig_total
}

fn fillTu10xBootDesc() void {
    @memset(boot_desc_blob[0..], 0);
    put32(boot_desc_blob[0..], 0 * 4, 4);
    put32(boot_desc_blob[0..], 1 * 4, 0);
    put32(boot_desc_blob[0..], 2 * 4, 256);
    put32(boot_desc_blob[0..], 3 * 4, 256);
    put32(boot_desc_blob[0..], 4 * 4, 256);
    put32(boot_desc_blob[0..], 8 * 4, 0);
    put32(boot_desc_blob[0..], 10 * 4, 256);
    put32(boot_desc_blob[0..], 12 * 4, 0);
}

fn seedMock32(off: u32, value: u32) void {
    const o: usize = off;
    std.mem.writeInt(u32, mock_gpu.mock_bar0[o..][0..4], value, .little);
}

fn countNeedle(hay: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var rest = hay;
    while (std.mem.indexOf(u8, rest, needle)) |at| {
        n += 1;
        rest = rest[at + needle.len ..];
    }
    return n;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
