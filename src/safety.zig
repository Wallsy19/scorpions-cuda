// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// safety — guardrails checked before any write stage of the transaction.
//
// The write path is still stubbed, but these checks are wired in now so the
// safe-by-default posture holds the moment any stage gains a real write. They
// are deliberately read-only and cost nothing when disabled.
//
// Four gates, all independent. Every call prints every gate's state first,
// then returns .hold if any one failed. The log alone tells you why a
// transaction did or did not fire.
//
//   1. CHIP-ID    PMC_BOOT_0 must carry a known NVIDIA architecture token
//                 (Turing / Ampere / Ada) and must not be 0x00000000,
//                 0xffffffff or the firmware refusal sentinel 0xbadf5040.
//   2. BDF PIN    \tx-select-bdf.txt, if present, restricts the transaction
//                 to one PCI address. A present-but-malformed file HOLDS -
//                 a typo must never widen the filter.
//   3. ARM FILES  Per-stage markers on the boot volume:
//                   \arm-m1-detach.txt   tx_detach
//                   \arm-m2-fwsec.txt    tx_fwsec
//                   \arm-m2-portal.txt   tx_portal
//                   \arm-m2-tensor.txt   post-booter host selector apply
//                   \arm-m3-booter.txt   tx_booter
//                 Content is not read for the four stage markers: presence
//                 alone is the arm. \arm-m2-tensor.txt content picks the
//                 selector profile (see tensor_profile.zig). The legacy
//                 \i_know_what_i_am_doing.txt, if present, counts as all
//                 stage markers including M2-tensor.
//                 any_armed is true when at least one stage is armed.
//   4. MENU       Active confirmation (confirmMenu), only after the above
//                 pass and only when any_armed. ENTER runs the armed stages,
//                 N starts the OS untouched, R is report-only. Nothing runs
//                 on inaction; a missing console fails closed, never to run.
//                 (countdownOk, the old passive window, is kept as legacy.)
//
// \dry-run.txt is not a fifth gate. When present it is reported before the
// arm-file lines; an arm file is still required.
//
// \manifest.sha256 is likewise not a fifth gate. Its state is printed before
// the arm-file lines. A missing manifest with no \skip-manifest.txt holds.
//
// \tx-tested-cards.txt is an additional gate between chip-id and BDF pin.
// The discovered card's VID:DID must be listed, or write stages hold.
// A missing list with no \skip-tested-cards.txt holds. Chip-id sanity
// still runs; the two checks are complementary.

const std = @import("std");
const uefi = std.os.uefi;
const pci = @import("pci.zig");
const files = @import("files.zig");
const console = @import("console.zig");
const logo = @import("logo.zig");
const reg = @import("reg.zig");
const dry_run = @import("dry_run.zig");
const manifest = @import("manifest.zig");
const cardlist = @import("cardlist.zig");
const mock_gpu = @import("mock_gpu.zig");
const sbr = @import("sbr.zig");
const tensor_profile = @import("tensor_profile.zig");

// ---------------------------------------------------------------------------
// 1. Arm files
// ---------------------------------------------------------------------------

/// Per-stage arm bits. Each field is true when that stage's own marker is
/// present, or when the legacy all-stages file is present.
pub const ArmState = struct {
    m1: bool,
    m2_fwsec: bool,
    m2_portal: bool,
    m2_tensor: bool,
    m3: bool,
};

fn anyArmed(arm: ArmState) bool {
    return arm.m1 or arm.m2_fwsec or arm.m2_portal or arm.m2_tensor or arm.m3;
}

/// Reads the per-stage arm files and the legacy all-stages file from the
/// boot volume. File CONTENT is not consulted: presence alone is the arm.
/// Absence of every marker is the default, so a stick without any arm file
/// never writes - "just plug it in" is safe.
pub fn armState() ArmState {
    const legacy = files.existsOnBoot(files.utf16("\\i_know_what_i_am_doing.txt"));
    return .{
        .m1 = legacy or files.existsOnBoot(files.utf16("\\arm-m1-detach.txt")),
        .m2_fwsec = legacy or files.existsOnBoot(files.utf16("\\arm-m2-fwsec.txt")),
        .m2_portal = legacy or files.existsOnBoot(files.utf16("\\arm-m2-portal.txt")),
        .m2_tensor = legacy or files.existsOnBoot(files.utf16("\\arm-m2-tensor.txt")),
        .m3 = legacy or files.existsOnBoot(files.utf16("\\arm-m3-booter.txt")),
    };
}

// ---------------------------------------------------------------------------
// 2. BDF pin (which exact card)
// ---------------------------------------------------------------------------

pub const BdfPin = struct {
    seg: usize,
    bus: usize,
    dev: usize,
    fun: usize,
};

/// A present-but-unparseable file is a distinct state from absent: absent
/// means "no filter, act on every mapped card" but a typo must not widen the
/// gate. `malformed` holds unconditionally.
pub const BdfState = union(enum) {
    absent, // no \tx-select-bdf.txt on the boot volume
    malformed, // file present but cannot be parsed - HOLD (fail-closed)
    pinned: BdfPin, // first valid line parsed
};

pub fn bdfPinState() BdfState {
    // Decide "missing" vs "unreadable" FIRST. files.readBoot collapses both
    // cases to null, which would otherwise map an unreadable file to "no
    // filter, all cards" - a regression on the same fail-open class as the
    // malformed-content path.
    const path = files.utf16("\\tx-select-bdf.txt");
    // existsOnBoot is not a presence test: it returns false on every
    // bootRoot/Open failure, not only NotFound. Probe with a tri-state so
    // only confirmed absence widens the pin; bootRoot miss or any other
    // open error holds as malformed.
    const root = files.bootRoot() orelse return .malformed;
    defer root.close() catch {};
    const pin_file = root.open(path, .read, .{}) catch |err| {
        return if (err == error.NotFound) .absent else .malformed;
    };
    pin_file.close() catch {};
    // 512 bytes so a user who stacks comment lines before the pin cannot
    // silently truncate the real line out of the buffer. files.readBoot
    // reads at most buf.len bytes and never errors on a larger file: a
    // too-small buffer would hide a valid BDF.
    var raw: [512]u8 = undefined;
    const data = files.readBoot(path, &raw) orelse return .malformed;
    var it = std.mem.splitAny(u8, data, "\r\n");
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t");
        if (line.len == 0 or line[0] == '#') continue;
        if (parseBdf(line)) |p| return .{ .pinned = p };
        // A first non-comment line that does not parse is a typo, not absence.
        return .malformed;
    }
    // Entirely blank or all-comment file is treated the same as a typo:
    // the operator put the file there on purpose and expects a pin.
    return .malformed;
}

fn parseBdf(s: []const u8) ?BdfPin {
    // "SSSS:BB:DD.F" with range checks per the PCI spec (bus 0..255, dev
    // 0..31, fun 0..7) and NO trailing junk. A line that parses as a BDF but
    // then has anything after it is rejected outright rather than ignored.
    var i: usize = 0;
    const seg = scanHex(s, &i) orelse return null;
    if (i >= s.len or s[i] != ':') return null;
    i += 1;
    const bus = scanHex(s, &i) orelse return null;
    if (bus > 0xff) return null;
    if (i >= s.len or s[i] != ':') return null;
    i += 1;
    const dev = scanHex(s, &i) orelse return null;
    if (dev > 0x1f) return null;
    if (i >= s.len or s[i] != '.') return null;
    i += 1;
    const fun = scanHex(s, &i) orelse return null;
    if (fun > 0x7) return null;
    if (i != s.len) return null; // trailing junk after the function field
    return .{ .seg = seg, .bus = bus, .dev = dev, .fun = fun };
}

fn scanHex(s: []const u8, i: *usize) ?usize {
    var v: usize = 0;
    var any = false;
    const max_nibbles: usize = @sizeOf(usize) * 2;
    var nibbles: usize = 0;
    while (i.* < s.len) : (i.* += 1) {
        const c = s[i.*];
        const d: u8 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => break,
        };
        if (nibbles >= max_nibbles) return null; // would wrap usize
        v = (v << 4) | d;
        any = true;
        nibbles += 1;
    }
    return if (any) v else null;
}

pub fn matchesBdf(gpu: pci.Gpu, pin: BdfPin) bool {
    return gpu.seg == pin.seg and gpu.bus == pin.bus and gpu.dev == pin.dev and gpu.fun == pin.fun;
}

// ---------------------------------------------------------------------------
// 3. Chip-id sanity on PMC_BOOT_0
// ---------------------------------------------------------------------------

/// A PMC_BOOT_0 value is plausible if bits [31:20] (12 bits) carry a known
/// NVIDIA architecture token and the whole value is not one of the firmware's
/// three "I refused that read" sentinels. Log evidence from TX-LOG-TRACE.txt:
/// a healthy TU10x 2060 reports `SAMPLE PMC_BOOT_0 chip-id = 0x162000a1 [ok]`
/// (arch = 0x162). The earlier `& 0xff` mask dropped the top nibble and the
/// check never matched any real card.
pub fn chipIdOk(boot0: u32) bool {
    if (boot0 == 0 or boot0 == 0xffffffff or boot0 == reg.PRIV_VIOLATION) return false;
    const arch: u32 = (boot0 >> 20) & 0xfff;
    // Architecture tokens seen across upstream log corpus:
    //   Turing (TU10x/TU11x) 0x162 / 0x164 / 0x166
    //   Ampere (GA10x)       0x172 / 0x174
    //   Ada    (AD10x)       0x192 / 0x194
    return arch == 0x162 or arch == 0x164 or arch == 0x166 or
        arch == 0x172 or arch == 0x174 or
        arch == 0x192 or arch == 0x194;
}

// ---------------------------------------------------------------------------
// 4. Countdown + any-key abort
// ---------------------------------------------------------------------------

pub const AbortReason = enum { timeout, key_pressed, no_console };

/// Hold for `secs` seconds, or exit early on any key press. On firmware with
/// no console input the function is defensive: it reports `.no_console`, not
/// `.timeout`, so a missing console never silently green-lights a write and
/// the caller can log the real reason.
pub fn abortWindow(secs: usize) AbortReason {
    const bs = uefi.system_table.boot_services orelse return .no_console;
    const con = uefi.system_table.con_in orelse return .no_console;
    // A failed reset means the console is flaky: treat it the same way as a
    // missing console - hold, never timeout-proceed.
    con.reset(false) catch return .no_console;
    var ticks: usize = secs * 10;
    while (ticks > 0) : (ticks -= 1) {
        if (con.readKeyStroke()) |_| {
            return .key_pressed;
        } else |err| switch (err) {
            // NotReady is the only "no key yet, keep polling" status. Any
            // other readKeyStroke error (DeviceError, Unsupported, ...) means
            // the operator cannot abort; fail closed to .no_console rather
            // than running out the window and returning .timeout.
            error.NotReady => {},
            else => return .no_console,
        }
        bs.stall(100_000) catch return .no_console;
    }
    return .timeout;
}

// ---------------------------------------------------------------------------
// Composite gates — reportState prints every state line and returns the
// three-gate decision; countdownOk is the fourth gate, called separately so
// the orchestrator can run it ONLY once the first three are open AND the
// family's asset files are actually on the stick. The old single call fired
// the "write stage begins in 5 s" line and the countdown on an armed stick
// that had no assets, which was a misleading log and 5 wasted seconds for
// a run that was never going to touch the card.
// ---------------------------------------------------------------------------

pub const Gate = enum { proceed, hold };

/// Gate pass before the countdown. Prints the state of each gate on every
/// call so the log always shows why a transaction did or did not fire;
/// returns `.proceed` only if chip-id, the device-ID whitelist, BDF, and
/// any_armed all pass.
pub fn reportState(gpu: pci.Gpu, boot0_sample: u32) Gate {
    var held = false;

    // --- MOCK-GPU (supplement; not a gate) ----------------------------------
    // Printed before the chip-id gate so operators see mock mode is live
    // before interpreting any register value below it.
    mock_gpu.report();

    // --- 1. CHIP-ID ---------------------------------------------------------
    if (chipIdOk(boot0_sample)) {
        console.printLine("SAFETY: PMC_BOOT_0 looks like a live NVIDIA chip id");
    } else {
        console.printLine("SAFETY: PMC_BOOT_0 does NOT look like a live NVIDIA chip id - hold");
        held = true;
    }

    // --- DEVICE-ID WHITELIST (additional; chip-id stays as it is) -----------
    // pci.Gpu stores device_id only. findDisplays already keeps NVIDIA
    // vendor 0x10de cards, so that constant is the VID for this check.
    cardlist.report(pci.nvidia, gpu.device_id);
    if (cardlist.verify(pci.nvidia, gpu.device_id) == .fail) {
        held = true;
    }

    // --- 2. BDF PIN ---------------------------------------------------------
    switch (bdfPinState()) {
        .absent => console.printLine("SAFETY: BDF pin \\tx-select-bdf.txt absent - no card filter"),
        .malformed => {
            console.printLine("SAFETY: BDF pin \\tx-select-bdf.txt is unparseable or unreadable - hold");
            held = true;
        },
        .pinned => |pin| {
            if (matchesBdf(gpu, pin)) {
                console.printLine("SAFETY: BDF pin matches this card");
            } else {
                console.printLine("SAFETY: BDF pin does NOT match this card - skipped");
                held = true;
            }
        },
    }

    // --- dry-run (supplement; not a gate, does not change `held`) -----------
    if (dry_run.requested()) {
        console.printLine("SAFETY: dry-run.txt present - writes will be logged only, no GPU state will change");
        console.printLine("DRY: dry-run mode is active - no card writes will happen even if gates open");
    }

    // --- SBR fallback (supplement; not a gate, does not change `held`) ------
    // Silent when the opt-in file is absent.
    sbr.report();

    // --- manifest (supplement printed before arm files; missing manifest
    //     with no opt-out holds so armed stages cannot load unchecked files)
    if (manifest.filePresent()) {
        var man_buf: [96]u8 = undefined;
        const man_line = std.fmt.bufPrint(&man_buf, "SAFETY: manifest.sha256 present - {d} entries, ready for hash checks", .{manifest.entryCount()}) catch "SAFETY: manifest.sha256 present - ready for hash checks";
        console.printLine(man_line);
    } else if (manifest.optOutActive()) {
        console.printLine("SAFETY: manifest.sha256 absent - opt-out marker \\skip-manifest.txt present, hash checks disabled");
    } else {
        console.printLine("SAFETY: manifest.sha256 absent - no opt-out marker, all stage arms will be held");
        held = true;
    }
    manifest.report();

    // --- 3. ARM FILES -------------------------------------------------------
    const legacy = files.existsOnBoot(files.utf16("\\i_know_what_i_am_doing.txt"));
    if (legacy) {
        console.printLine("SAFETY: arm file \\i_know_what_i_am_doing.txt present");
    }
    const arm = armState();
    if (arm.m1) {
        console.printLine("SAFETY: arm-m1-detach.txt present");
    } else {
        console.printLine("SAFETY: arm-m1-detach.txt absent - M1 will be skipped");
    }
    if (arm.m2_fwsec) {
        console.printLine("SAFETY: arm-m2-fwsec.txt present");
    } else {
        console.printLine("SAFETY: arm-m2-fwsec.txt absent - M2 will be skipped");
    }
    if (arm.m2_portal) {
        console.printLine("SAFETY: arm-m2-portal.txt present");
    } else {
        console.printLine("SAFETY: arm-m2-portal.txt absent - M2 portal helpers will be skipped");
    }
    tensor_profile.report(tensor_profile.parse(files.utf16("\\arm-m2-tensor.txt")));
    if (arm.m3) {
        console.printLine("SAFETY: arm-m3-booter.txt present");
    } else {
        console.printLine("SAFETY: arm-m3-booter.txt absent - M3 will be skipped");
    }
    var summary_buf: [96]u8 = undefined;
    const summary = std.fmt.bufPrint(&summary_buf, "SAFETY: arm summary - M1:{s} M2:{s} M2p:{s} M3:{s}", .{
        if (arm.m1) "present" else "absent",
        if (arm.m2_fwsec) "present" else "absent",
        if (arm.m2_portal) "present" else "absent",
        if (arm.m3) "present" else "absent",
    }) catch "SAFETY: arm summary - truncated";
    console.printLine(summary);

    const any_armed = anyArmed(arm);
    if (!any_armed) {
        held = true;
    }

    return if (held) .hold else .proceed;
}

/// Fourth gate: the countdown. Call only after reportState returned .proceed
/// AND the family's asset files are present, so the "write stage begins"
/// line is only ever printed when stages could really run.
pub fn countdownOk(secs: usize) Gate {
    console.printLine("SAFETY: all gates open - write stage begins in 5 s, press any key to abort");
    switch (abortWindow(secs)) {
        .timeout => return .proceed,
        .key_pressed => {
            console.printLine("SAFETY: operator pressed a key - aborting, no GPU writes");
            return .hold;
        },
        .no_console => {
            console.printLine("SAFETY: no console input available, cannot confirm abort window - hold");
            return .hold;
        },
    }
}

// ---------------------------------------------------------------------------
// Active confirmation menu (replaces the passive countdown for the write
// path). Unlike countdownOk, NOTHING proceeds on inaction: the menu blocks
// until the operator presses ENTER (run), N (start as usual) or R (report
// only). A missing console fails closed to .no_console, never to run. This
// mirrors Scorpions Rebar's menu so both projects confirm the same way.
// ---------------------------------------------------------------------------

pub const Choice = enum { run, normal, report, no_console };

/// Writes the menu's lines: from `cell` down on the drawn screen, or one after
/// the other where there is none. The log gets the same text either way.
const MenuText = struct {
    cell: ?logo.Cell,

    fn line(self: *MenuText, color: Color, text: []const u8) void {
        self.key("", color, text);
    }

    /// `name` in yellow, then what it does.
    fn key(self: *MenuText, name: []const u8, color: Color, text: []const u8) void {
        if (self.cell) |*c| {
            logo.moveTo(c.*);
            c.row += 1;
            if (name.len > 0) {
                logo.paint(.yellow);
                console.print(name);
            }
            logo.paint(color);
        } else console.print(name);
        console.printLine(text);
        if (self.cell != null) logo.paint(.lightgray);
    }
};
const Color = uefi.protocol.SimpleTextOutput.Attribute.ForegroundColor;

/// Print the armed-stage summary and the three key options.
fn printMenu(arm: ArmState, cell: ?logo.Cell) void {
    var m: MenuText = .{ .cell = cell };
    m.line(.lightgray, "");
    m.line(.lightgray, "Armed stages to run on this card:");
    m.line(.lightgray, if (arm.m1) "  M1 detach   armed" else "  M1 detach   off");
    m.line(.lightgray, if (arm.m2_fwsec) "  M2 fwsec    armed" else "  M2 fwsec    off");
    m.line(.lightgray, if (arm.m2_portal) "  M2 portal   armed" else "  M2 portal   off");
    m.line(.lightgray, if (arm.m2_tensor) "  M2 tensor   armed" else "  M2 tensor   off");
    if (arm.m3) m.line(.lightred, "  M3 booter   armed  - writes the card") else m.line(.lightgray, "  M3 booter   off");
    m.line(.lightgray, "");
    m.key("  [ENTER]", .white, "   run the armed stages");
    m.key("  [N]", .white, "       do nothing, start as always");
    m.key("  [R]", .white, "       report only; nothing is changed");
    m.line(.lightgray, "");
    m.line(.lightgray, "Waiting for your choice - nothing runs on its own.");
}

/// Fourth gate, active form. Blocks until the operator chooses. ENTER runs
/// the armed stages; N starts the OS without touching the card; R is a
/// report-only exit. Unrecognised keys are ignored and the menu keeps
/// waiting. A firmware with no console input, or a console device error,
/// returns .no_console so the absence of a human choice never green-lights
/// a write.
pub fn confirmMenu(arm: ArmState) Choice {
    const bs = uefi.system_table.boot_services orelse return .no_console;
    const con = uefi.system_table.con_in orelse return .no_console;
    const cell = logo.open();
    defer if (cell != null) logo.close();
    printMenu(arm, cell);
    con.reset(false) catch {};
    while (true) {
        if (con.readKeyStroke()) |key| {
            const u = key.unicode_char;
            // 0x0d CR / 0x0a LF: ENTER on either line ending.
            if (u == 0x0d or u == 0x0a) {
                console.printLine("SAFETY: operator chose ENTER - running the armed stages");
                return .run;
            }
            if (u == 'n' or u == 'N') {
                console.printLine("SAFETY: operator chose N - no GPU writes, starting as usual");
                return .normal;
            }
            if (u == 'r' or u == 'R') {
                console.printLine("SAFETY: operator chose R - report only, nothing changed");
                return .report;
            }
            // Any other key: ignore and keep waiting.
        } else |err| switch (err) {
            error.NotReady => {}, // no key yet - keep polling
            else => {
                console.printLine("SAFETY: console read error - holding, no GPU writes");
                return .no_console;
            },
        }
        bs.stall(1_000) catch return .no_console; // 1 ms: a key acts at once
    }
}

/// Legacy wrapper kept for tests and any external caller; equivalent to the
/// orchestrator's two-step call. New code should prefer reportState +
/// (assets.present) + countdownOk.
pub fn gateForWrite(gpu: pci.Gpu, boot0_sample: u32) Gate {
    if (reportState(gpu, boot0_sample) == .hold) return .hold;
    return countdownOk(5);
}

test "chipIdOk accepts known architectures and rejects sentinels" {
    // Every whitelisted architecture token, so a future drop from the
    // compare list fails the test instead of silently rejecting cards.
    try std.testing.expect(chipIdOk(0x162000a1)); // TU10x 2060, from TX-LOG-TRACE
    try std.testing.expect(chipIdOk(0x164000a1));
    try std.testing.expect(chipIdOk(0x166000a1));
    try std.testing.expect(chipIdOk(0x172000a1));
    try std.testing.expect(chipIdOk(0x174000a1));
    try std.testing.expect(chipIdOk(0x192000a1));
    try std.testing.expect(chipIdOk(0x194000a1));
    try std.testing.expect(!chipIdOk(0));
    try std.testing.expect(!chipIdOk(0xffffffff));
    try std.testing.expect(!chipIdOk(reg.PRIV_VIOLATION));
    try std.testing.expect(!chipIdOk(0x062000a1)); // low byte of arch alone must not match
    try std.testing.expect(!chipIdOk(0x140000a1)); // Volta, not in scope
    try std.testing.expect(!chipIdOk(0x1a2000a1)); // between Ampere and Ada - must not slip through
}

test "parseBdf is strict" {
    const p = parseBdf("0000:01:00.0").?;
    try std.testing.expectEqual(@as(usize, 1), p.bus);
    try std.testing.expectEqual(@as(usize, 0), p.fun);
    const u = parseBdf("0000:AF:1F.7").?; // uppercase hex, boundary values
    try std.testing.expectEqual(@as(usize, 0xaf), u.bus);
    try std.testing.expectEqual(@as(usize, 0x1f), u.dev);
    try std.testing.expectEqual(@as(usize, 7), u.fun);
    try std.testing.expect(parseBdf("0000:01:00") == null); // missing function
    try std.testing.expect(parseBdf("0000:01:00.0xyz") == null); // trailing junk
    try std.testing.expect(parseBdf("0000:01:00.0.1") == null);
    try std.testing.expect(parseBdf("0000:100:00.0") == null); // bus > 0xff
    try std.testing.expect(parseBdf("0000:01:20.0") == null); // dev > 0x1f
    try std.testing.expect(parseBdf("0000:01:00.8") == null); // fun > 7
    try std.testing.expect(parseBdf("11111111111111111:01:00.0") == null); // would wrap usize
    // Exactly 16 hex digits must succeed (fills usize exactly on x86_64).
    try std.testing.expect(parseBdf("ffffffffffffffff:01:00.0") != null);
}
