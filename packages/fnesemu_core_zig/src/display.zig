//! The picture of the GS: the read circuit that is enabled, 2 before 1, at the size of its display rectangle. The merge of both circuits is not there.

const std = @import("std");
const bits = @import("bits.zig");
const vram = @import("vram.zig");
const gs_ = @import("gs.zig");
const gspriv = @import("gspriv.zig");
const Machine = @import("machine.zig").Machine;
const Size = @import("fields.zig").Size;

const field = gs_.field;

const p_pmode = 0;
const p_dispfb1 = 7;
const visible_lines = 240;

/// What the picture reads from the local memory.
const Scan = struct {
    width: u32,
    height: u32,
    psm: u32,
    bp: u32,
    bw: u32,
    x: u32,
    y: u32,
    magv: u32,
    interlaced: bool,
    consecutive: bool,
    parity: u1,
};

fn scan(m: *const Machine) ?Scan {
    const reg = &m.gsp.reg;
    const mode = reg[p_pmode];
    if (mode & 3 == 0) return null;
    const second: usize = if (mode & 2 != 0) 2 else 0;
    const fb = reg[p_dispfb1 + second];
    const area = reg[p_dispfb1 + 1 + second];
    const smode2 = reg[gspriv.p_smode2];
    const interlaced = smode2 & 1 != 0;
    const magv = field(area, 27, 3);
    const width = (field(area, 32, 0xfff) + 1) / (field(area, 23, 15) + 1);
    // the CRT shows at most the visible lines of an NTSC frame
    const visible: u32 = if (interlaced) visible_lines * 2 else visible_lines;
    const shown = @min(field(area, 44, 0x7ff) + 1, visible);
    const height = if (interlaced) (shown + 1) / 2 else shown / (magv + 1);
    if (width == 0 or height == 0 or width > 2048) return null;
    return .{
        .width = width,
        .height = height,
        .psm = field(fb, 15, 31),
        .bp = field(fb, 0, 0x1ff) * 32,
        .bw = field(fb, 9, 63),
        .x = field(fb, 32, 0x7ff),
        .y = field(fb, 43, 0x7ff),
        .magv = magv,
        .interlaced = interlaced,
        .consecutive = smode2 & 2 != 0,
        .parity = @truncate(m.gsp.field),
    };
}

/// Reads a row of the picture as RGBA pixels.
fn readRow(local: *const vram.Vram, c: Scan, y: u32, to: []u32) void {
    const l = vram.layout(c.psm);
    const r = vram.row(l, c.bp, l.pagesInRow(c.bw), y);
    if (c.psm == vram.ct32 or c.psm == vram.ct24) {
        for (to, 0..) |*p, i| p.* = 0xff000000 | (local.word(vram.unit32(r, c.x + @as(u32, @intCast(i)))) & 0xffffff);
        return;
    }
    const narrow = c.psm == vram.ct16 or c.psm == vram.ct16s;
    for (to, 0..) |*p, i| {
        const v = local.read(c.psm, vram.unitIn(l, r, c.x + @as(u32, @intCast(i))));
        p.* = if (narrow) bits.rgba5551(v, 0xff) else 0xff000000 | (v & 0xffffff);
    }
}

/// Makes the picture of the display, or the field that ends when it is interlaced. A field that has not `completed` only answers a read.
pub fn readPicture(m: *Machine, completed: bool) void {
    const f = &m.fields;
    const c = scan(m) orelse {
        _ = f.picture(.{ .width = 0, .height = 0, .display_width = 0, .display_height = 0 });
        return;
    };
    const size: Size = .{ .width = c.width, .height = c.height, .display_width = 320, .display_height = c.height };
    const known = switch (c.psm) {
        vram.ct32, vram.ct24, vram.ct16, vram.ct16s, vram.t8, vram.t4, vram.t8h => true,
        else => false,
    };
    if (!known) {
        @memset(f.picture(.{ .width = c.width, .height = c.height, .display_width = c.width, .display_height = c.height }), 0);
        return;
    }
    const to = if (c.interlaced) f.beginField(c.width, c.height, 320, c.height) else f.picture(size);
    for (0..c.height) |y_| {
        const y: u32 = @intCast(y_);
        // FFMD tells whether the field takes every row or every other
        const line = if (c.interlaced and !c.consecutive) y * 2 + c.parity else y;
        const at = c.y + if (c.interlaced) line / (c.magv + 1) else line;
        readRow(&m.gs.local, c, at, to[y * c.width ..][0..c.width]);
    }
    if (c.interlaced) {
        if (completed) f.commitField(c.parity) else f.publishField(c.parity);
    }
}

/// Makes the picture for the host when no field has completed.
pub fn show(m: *Machine) void {
    if (m.gsp.reg[gspriv.p_smode2] & 1 != 0 and m.fields.has_planes) return;
    gspriv.sync(m);
    readPicture(m, false);
}
