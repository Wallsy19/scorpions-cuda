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
const reg = @import("../reg.zig");
const chain = @import("../chain.zig");
const mock_gpu = @import("../mock_gpu.zig");
const family = @import("../family.zig");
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
    const assets = [_]Asset{
        .{ .path = "\\booter_load_tu10x.bin", .bytes = small_blobs[0][0..] },
        .{ .path = "\\fwimage_tu10x.bin", .bytes = fwimage_blob[0..] },
        .{ .path = "\\fwsignature_tu10x.bin", .bytes = small_blobs[1][0..] },
        .{ .path = "\\gsp_boot_desc_tu10x.bin", .bytes = small_blobs[2][0..] },
        .{ .path = "\\gsp_boot_tu10x.bin", .bytes = small_blobs[3][0..] },
        .{ .path = "\\sec2_bl_tu10x.bin", .bytes = small_blobs[4][0..] },
        .{ .path = "\\v67-tu10x-four-plm.bin", .bytes = small_blobs[5][0..] },
    };
    var man_assets: [7]manifest_gen.Asset = undefined;
    for (assets, 0..) |a, i| man_assets[i] = .{ .path = a.path, .bytes = a.bytes };
    const manifest = manifest_gen.writeManifest(&manifest_buf, &man_assets) orelse {
        return failReport("tu104-dryrun-m1", "manifest_gen could not format the 7-entry manifest");
    };

    sim_files.seedStick("\\dry-run.txt", "");
    sim_files.seedStick("\\arm-m1-detach.txt", "");
    sim_files.seedStick("\\tx-tested-cards.txt", "10de:1e89\n");
    sim_files.seedStick("\\nvuu-stick.json", nvuu_json);
    sim_files.seedStick("\\gsp-gate.txt", gsp_gate_text);
    sim_files.seedStick("\\manifest.sha256", manifest);
    sim_files.seedStick("\\mock-gpu.txt", "10de:1e89:tu10x\n");
    for (assets) |a| sim_files.seedStick(a.path, a.bytes);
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
