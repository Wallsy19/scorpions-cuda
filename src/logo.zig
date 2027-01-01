// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// The scorpion in the top left corner of the confirmation menu, with the
// project's page under it, and where the menu's text goes. Same places as in
// Scorpions Rebar (src/logo.rs), but on a small screen the logo shrinks and the
// text moves right instead of the logo being left out. Only pixels on the screen change; the
// screen's mode is never touched. Every failure falls back to plain text.

const std = @import("std");
const uefi = std.os.uefi;
const GraphicsOutput = uefi.protocol.GraphicsOutput;
const SimpleTextOutput = uefi.protocol.SimpleTextOutput;
const Color = SimpleTextOutput.Attribute.ForegroundColor;

/// 1440 x 1440 pixels in 64 colours (Rebar's logo/pack.py): width, height, the
/// number of colours, their red, green and blue, then runs of colour numbers.
const data = @embedFile("logo.bin");
const link = "github.com/Wallsy19/scorpions-cuda";
const title = "SCORPIONS CUDA";

/// A character of UEFI's own font, in pixels.
const glyph_w = 8;
const glyph_h = 19;
/// The logo's distance from the screen's edges, in pixels.
const pad = 24;
/// The text's width in columns.
const block = 50;
/// Rows the title and the menu need, with one spare so nothing scrolls.
const rows_needed = 15;

pub const Size = struct { w: usize, h: usize };
pub const Cell = struct { col: usize, row: usize };
pub const Art = struct { x: usize, y: usize, size: usize };

pub const Layout = struct {
    /// Null only without a screen to draw on, or with no room at all.
    art: ?Art = null,
    /// The project's page, if there is room for it under the logo.
    link: ?Cell = null,
    text: Cell,
};

/// The layout for a console of `cols` x `rows` characters, which the firmware
/// centres on a screen of `pixels`: text in the middle, a third of the way
/// down; logo top left, a third of the screen high or as much as fits beside
/// the text. Where that is under 160 pixels, the text goes to the right edge.
pub fn layout(pixels: ?Size, cols: usize, rows: usize) Layout {
    const width: usize = @min(block, cols -| 1);
    const margin = (cols - width) / 2;
    var l: Layout = .{ .text = .{
        .col = margin,
        .row = if (rows >= 30) rows / 3 else @min(2, rows -| 1),
    } };
    const px = pixels orelse return l;
    if (cols == 0 or rows == 0) return l;
    // Characters smaller than UEFI's own font where that would not fit.
    const gw: usize = @min(glyph_w, px.w / cols);
    const gh: usize = @min(glyph_h, px.h / rows);
    if (gw == 0 or gh == 0) return l;
    const left = (px.w - cols * gw) / 2;
    const top = (px.h - rows * gh) / 2;

    const want = px.h / 3;
    var room = (left + margin * gw) -| (pad + 2 * gw);
    if (room < @min(want, 160)) {
        l.text.col = cols - width - 1;
        room = (left + l.text.col * gw) -| (pad + 2 * gw);
    }
    const size: usize = @min(want, room);
    if (size == 0) return l;
    l.art = .{ .x = pad, .y = pad, .size = size };

    const x = (pad + size / 2) -| (link.len * gw / 2);
    const y = pad + size + gh / 2;
    if (x >= left and y >= top) {
        const col = (x - left + gw - 1) / gw;
        const row = (y - top + gh - 1) / gh;
        if (row < rows and col + link.len < l.text.col) l.link = .{ .col = col, .row = row };
    }
    return l;
}

const Image = struct { w: usize, h: usize, palette: []const u8, runs: []const u8 };

fn image() ?Image {
    if (data.len < 5) return null;
    const w: usize = std.mem.readInt(u16, data[0..2], .little);
    const h: usize = std.mem.readInt(u16, data[2..4], .little);
    const end = 5 + 3 * @as(usize, data[4]);
    if (w == 0 or h == 0 or data.len < end) return null;
    return .{ .w = w, .h = h, .palette = data[5..end], .runs = data[end..] };
}

/// A byte b below 128 is the next byte b + 1 times; one of 128 or more is the
/// next b - 127 bytes as they are. True when the runs fill `out` exactly and
/// every colour number is below `colours`.
fn unpack(runs: []const u8, colours: usize, out: []u8) bool {
    var i: usize = 0;
    var o: usize = 0;
    while (i < runs.len) {
        const b: usize = runs[i];
        i += 1;
        const len = if (b < 128) b + 1 else b - 127;
        const take = if (b < 128) 1 else len;
        if (len > out.len - o or take > runs.len - i) return false;
        if (b < 128) @memset(out[o..][0..len], runs[i]) else @memcpy(out[o..][0..len], runs[i..][0..len]);
        i += take;
        o += len;
    }
    if (o != out.len) return false;
    for (out) |c| if (c >= colours) return false;
    return true;
}

/// Row `y` of the logo at `size` x `size`, each pixel averaged over the ones it
/// covers. shortcut: above 1440 pixels (a screen over 4320 high) it repeats
/// pixels instead of blending them as Rebar does.
fn scaleRow(img: Image, pixels: []const u8, size: usize, y: usize, out: []GraphicsOutput.BltPixel) void {
    const y0 = y * img.h / size;
    const y1 = @max((y + 1) * img.h / size, y0 + 1);
    for (out[0..size], 0..) |*p, x| {
        const x0 = x * img.w / size;
        const x1 = @max((x + 1) * img.w / size, x0 + 1);
        var sum: [3]usize = .{ 0, 0, 0 };
        for (y0..y1) |sy| {
            for (pixels[sy * img.w + x0 .. sy * img.w + x1]) |c| {
                for (&sum, img.palette[3 * @as(usize, c) ..][0..3]) |*s, v| s.* += v;
            }
        }
        const n = (y1 - y0) * (x1 - x0);
        p.* = .{ .red = @intCast(sum[0] / n), .green = @intCast(sum[1] / n), .blue = @intCast(sum[2] / n), .reserved = 0 };
    }
}

/// The screen the text goes to: the console's own, or else the firmware's first.
fn screen() ?*GraphicsOutput {
    const bs = uefi.system_table.boot_services orelse return null;
    if (uefi.system_table.console_out_handle) |h| {
        if (bs.handleProtocol(GraphicsOutput, h) catch null) |gop| return gop;
    }
    const handles = (bs.locateHandleBuffer(.{ .by_protocol = &GraphicsOutput.guid }) catch return null) orelse return null;
    defer bs.freePool(@ptrCast(@alignCast(handles.ptr))) catch {};
    if (handles.len == 0) return null;
    return bs.handleProtocol(GraphicsOutput, handles[0]) catch null;
}

fn screenSize(gop: *GraphicsOutput) ?Size {
    // Firmware may leave these null although the binding says it cannot.
    const mode = @as(*const ?*GraphicsOutput.Mode, @ptrCast(&gop.mode)).* orelse return null;
    const info = @as(*const ?*GraphicsOutput.Mode.Info, @ptrCast(&mode.info)).* orelse return null;
    return .{ .w = info.horizontal_resolution, .h = info.vertical_resolution };
}

fn draw(gop: *GraphicsOutput, at: Art) void {
    const bs = uefi.system_table.boot_services orelse return;
    const img = image() orelse return;
    const pixels = bs.allocatePool(.loader_data, img.w * img.h) catch return;
    defer bs.freePool(pixels.ptr) catch {};
    // The whole logo in one go, so that it does not build up line by line.
    const buf = bs.allocatePool(.loader_data, at.size * at.size * @sizeOf(GraphicsOutput.BltPixel)) catch return;
    defer bs.freePool(buf.ptr) catch {};
    if (!unpack(img.runs, img.palette.len / 3, pixels)) return;
    const out: [*]GraphicsOutput.BltPixel = @ptrCast(buf.ptr);
    for (0..at.size) |y| scaleRow(img, pixels, at.size, y, out[y * at.size ..][0..at.size]);
    gop.blt(out, .blt_buffer_to_video, 0, 0, at.x, at.y, at.size, at.size, 0) catch return;
}

var drawn: ?struct { gop: *GraphicsOutput, art: Art } = null;

/// What is written next comes in `color`, on black.
pub fn paint(color: Color) void {
    const con = uefi.system_table.con_out orelse return;
    con.setAttribute(.{ .foreground = color }) catch {};
}

/// What is written next starts at `cell`.
pub fn moveTo(cell: Cell) void {
    const con = uefi.system_table.con_out orelse return;
    con.setCursorPosition(cell.col, cell.row) catch {};
}

fn show(comptime text: []const u8) void {
    const con = uefi.system_table.con_out orelse return;
    _ = con.outputString(std.unicode.utf8ToUtf16LeStringLiteral(text)) catch {};
}

/// Clears the screen, draws the logo where it fits and writes the page and the
/// title. Returns where the menu's first line goes, or null when the console's
/// size is unknown or too small: then nothing was cleared and the caller
/// prints plain lines.
pub fn open() ?Cell {
    const con = uefi.system_table.con_out orelse return null;
    const mode = @as(*const ?*SimpleTextOutput.Mode, @ptrCast(&con.mode)).* orelse return null;
    const geo = con.queryMode(mode.mode) catch return null;
    if (geo.columns <= block) return null;
    const gop = screen();
    const l = layout(if (gop) |g| screenSize(g) else null, geo.columns, geo.rows);
    if (l.text.row + rows_needed > geo.rows) return null;
    con.setCursorPosition(0, 0) catch return null;

    paint(.lightgray);
    con.clearScreen() catch return null;
    drawn = null;
    con.enableCursor(false) catch {};
    if (gop) |g| if (l.art) |a| {
        drawn = .{ .gop = g, .art = a };
        draw(g, a);
    };
    if (l.link) |at| {
        moveTo(at);
        show(link);
    }
    moveTo(l.text);
    paint(.lightred);
    show(title);
    moveTo(.{ .col = l.text.col, .row = l.text.row + 1 });
    paint(.red);
    show("-----------------------------------");
    paint(.lightgray);
    return .{ .col = l.text.col, .row = l.text.row + 2 };
}

/// An empty screen in plain colours again, so that later lines do not scroll
/// the logo along. Firmware may clear only the part its characters cover, and
/// the logo can lie outside it: that is blanked here.
pub fn close() void {
    if (drawn) |d| {
        var black = [1]GraphicsOutput.BltPixel{.{ .blue = 0, .green = 0, .red = 0, .reserved = 0 }};
        d.gop.blt(&black, .blt_video_fill, 0, 0, d.art.x, d.art.y, d.art.size, d.art.size, 0) catch {};
        drawn = null;
    }
    const con = uefi.system_table.con_out orelse return;
    paint(.lightgray);
    con.clearScreen() catch {};
}

test "the logo goes top left and the text in the middle, as in Rebar" {
    const eq = std.testing.expectEqualDeep;
    const art = struct {
        fn of(size: usize) Art {
            return .{ .x = 24, .y = 24, .size = size };
        }
    }.of;
    // Columns of the page differ from Rebar's by one at most: its name is shorter.
    try eq(Layout{ .art = art(360), .link = .{ .col = 9, .row = 21 }, .text = .{ .col = 95, .row = 18 } }, layout(.{ .w = 1920, .h = 1080 }, 240, 56));
    try eq(Layout{ .art = art(480), .link = .{ .col = 16, .row = 27 }, .text = .{ .col = 135, .row = 25 } }, layout(.{ .w = 2560, .h = 1440 }, 320, 75));
    try eq(Layout{ .art = art(720), .link = .{ .col = 31, .row = 40 }, .text = .{ .col = 215, .row = 37 } }, layout(.{ .w = 3840, .h = 2160 }, 480, 113));
    try eq(Layout{ .art = art(256), .link = .{ .col = 2, .row = 15 }, .text = .{ .col = 39, .row = 13 } }, layout(.{ .w = 1024, .h = 768 }, 128, 40));
    // 80 x 25 in the middle of 1920 x 1080: the logo is outside it, no room for the page.
    try eq(Layout{ .art = art(360), .text = .{ .col = 15, .row = 2 } }, layout(.{ .w = 1920, .h = 1080 }, 80, 25));
    // Small or upright screens: a smaller logo, the text moved right if need be.
    try eq(Layout{ .art = art(160), .text = .{ .col = 25, .row = 10 } }, layout(.{ .w = 800, .h = 600 }, 100, 31));
    try eq(Layout{ .art = art(160), .text = .{ .col = 29, .row = 2 } }, layout(.{ .w = 640, .h = 480 }, 80, 25));
    try eq(@as(usize, 296), layout(.{ .w = 1080, .h = 1920 }, 135, 101).art.?.size);
    // No screen to draw on.
    try eq(Layout{ .text = .{ .col = 95, .row = 18 } }, layout(null, 240, 56));
    _ = layout(.{ .w = 0, .h = 0 }, 0, 0);
}

test "the logo unpacks and scales" {
    const a = std.testing.allocator;
    const img = image().?;
    const pixels = try a.alloc(u8, img.w * img.h);
    defer a.free(pixels);
    const colours = img.palette.len / 3;
    try std.testing.expect(!unpack(img.runs[0 .. img.runs.len - 1], colours, pixels));
    try std.testing.expect(!unpack(img.runs, colours, pixels[1..]));
    try std.testing.expect(!unpack(img.runs, 1, pixels));
    try std.testing.expect(unpack(img.runs, colours, pixels));
    // Black corners, so that no square shows on the black screen; red inside.
    for ([_]usize{ 160, 256, 360, 480, 720, 1440, 2160 }) |size| {
        const out = try a.alloc(GraphicsOutput.BltPixel, size);
        defer a.free(out);
        for ([_]usize{ 0, size / 2, size - 1 }) |y| {
            scaleRow(img, pixels, size, y, out);
            for ([_]usize{ 0, size - 1 }) |x| {
                try std.testing.expect(out[x].red == 0 and out[x].green == 0 and out[x].blue == 0);
            }
            if (y == size / 2) {
                for (out) |p| {
                    if (p.red > 0x80) break;
                } else return error.NoRed;
            }
        }
    }
}
