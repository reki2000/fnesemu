//! The general registers of the GS, the vertex queue and the transfers.

const std = @import("std");
const bits = @import("bits.zig");
const vram = @import("vram.zig");
const raster = @import("raster.zig");
const State = @import("state.zig").State;

const low = bits.low;

const prim_point = 0;
const prim_line = 1;
const prim_triangle = 3;
const prim_triangle_fan = 5;
const prim_sprite = 6;

// The registers that are read by name; those of the second context follow the first.
pub const r_prim = 0x00;
pub const r_tex0 = 0x06;
pub const r_clamp = 0x08;
pub const r_tex1 = 0x14;
pub const r_xyoffset = 0x18;
pub const r_prmodecont = 0x1a;
pub const r_prmode = 0x1b;
pub const r_texclut = 0x1c;
pub const r_miptbp1 = 0x34;
pub const r_miptbp2 = 0x36;
pub const r_texa = 0x3b;
pub const r_fogcol = 0x3d;
pub const r_scissor = 0x40;
pub const r_alpha = 0x42;
pub const r_dimx = 0x44;
pub const r_dthe = 0x45;
pub const r_colclamp = 0x46;
pub const r_test = 0x47;
pub const r_pabe = 0x49;
pub const r_fba = 0x4a;
pub const r_frame = 0x4c;
pub const r_zbuf = 0x4e;
pub const r_bitbltbuf = 0x50;
pub const r_trxpos = 0x51;
pub const r_trxreg = 0x52;
pub const r_trxdir = 0x53;

/// The TEX0 fields that TEX2 replaces: PSM and the CLUT fields.
const tex2_mask: u64 = 0xffffffe003f00000;

pub const Tex0 = packed struct(u64) {
    tbp: u14,
    tbw: u6,
    psm: u6,
    tw: u4,
    th: u4,
    tcc: bool,
    tfx: u2,
    cbp: u14,
    cpsm: u4,
    csm: bool,
    csa: u5,
    cld: u3,

    pub fn clutFormat(t: Tex0) u32 {
        return switch (t.cpsm) {
            0 => vram.ct32,
            1 => vram.ct24,
            10 => vram.ct16s,
            else => vram.ct16,
        };
    }

    /// The first buffer entry of the texture: CSA selects a group of 16 entries for the 4-bit formats and for the 16-bit CLUT formats.
    pub fn clutStart(t: Tex0) u32 {
        if (vram.storageBits(t.clutFormat()) == 16) return @as(u32, t.csa) * 16;
        if (vram.pixelBits(t.psm) == 4) return @as(u32, t.csa & 15) * 16;
        return 0;
    }
};

const BitBltBuf = packed struct(u64) {
    sbp: u14,
    _0: u2,
    sbw: u6,
    _1: u2,
    spsm: u6,
    _2: u2,
    dbp: u14,
    _3: u2,
    dbw: u6,
    _4: u2,
    dpsm: u6,
    _5: u2,
};

/// The bits of a register value from `at`.
pub inline fn field(v: u64, at: u6, mask: u32) u32 {
    return @as(u32, @truncate(v >> at)) & mask;
}

/// A vertex of the primitive being assembled. The position is in 12.4 fixed point before the offset is applied, as are the texel coordinates.
pub const Vertex = struct {
    x: i32 = 0,
    y: i32 = 0,
    z: u32 = 0,
    r: i32 = 0,
    g: i32 = 0,
    b: i32 = 0,
    a: i32 = 0,
    f: i32 = 0,
    s: u32 = 0,
    t: u32 = 0,
    q: u32 = 0,
    u: i32 = 0,
    v: i32 = 0,

    fn state(v: *Vertex, s: *State) void {
        s.count(10);
        s.ints(.{ &v.x, &v.y, &v.z, &v.r, &v.g, &v.b, &v.a, &v.f, &v.u, &v.v });
        s.count(3);
        s.float(&v.s);
        s.float(&v.t);
        s.float(&v.q);
    }
};

/// The order of the registers of a context in a state, by that of the first.
const context_regs = [12]u8{ 0x06, 0x14, 0x08, 0x18, 0x40, 0x42, 0x47, 0x4a, 0x4c, 0x4e, 0x34, 0x36 };
/// The order of the other registers in a state.
const state_regs = [15]u8{ 0x00, 0x1b, 0x1a, 0x1c, 0x22, 0x3b, 0x3d, 0x44, 0x45, 0x46, 0x49, 0x50, 0x51, 0x52, 0x53 };

pub const Gs = struct {
    reg: [128]u64 = @splat(0),
    clut: [512]u32 = @splat(0),
    cbp0: u32 = 0,
    cbp1: u32 = 0,
    /// the attributes of the next vertex; the position is not used
    cur: Vertex = .{ .q = 0x3f800000 },
    /// the vertices, by the order of `order`: the three of the queue and the one that is filled next
    vert: [4]Vertex = @splat(.{}),
    order: [4]u2 = .{ 0, 1, 2, 3 },
    count: u32 = 0,
    trx_x: u32 = 0,
    trx_y: u32 = 0,
    trx_left: u32 = 0,
    acc_bits: u32 = 0,
    acc: u64 = 0,
    local: vram.Vram = .{},
    /// the decoded entries of the CLUT of the last indexed texture, and what they were made of
    palette: [256]u32 = @splat(0),
    clut_changes: u32 = 1,
    pal_changes: u32 = 0,
    pal_source: u32 = 0,
    pal_texa: u64 = 0,

    /// Sets what is not 0 after a power on, in a cleared GS.
    pub fn powerOn(g: *Gs) void {
        g.reg[r_prmodecont] = 1;
        g.reg[r_colclamp] = 1;
        g.reg[r_trxdir] = 3;
    }

    pub fn writeRegister(g: *Gs, r: u32, data: u64) void {
        switch (r) {
            r_prim => {
                g.reg[r_prim] = data & 0x7ff;
                g.count = 0;
            },
            0x01 => {
                const c: [4]u8 = @bitCast(low(u32, data));
                g.cur.r = c[0];
                g.cur.g = c[1];
                g.cur.b = c[2];
                g.cur.a = c[3];
                g.cur.q = @truncate(data >> 32);
            },
            0x02 => {
                g.cur.s = @truncate(data);
                g.cur.t = @truncate(data >> 32);
            },
            0x03 => {
                g.cur.u = @intCast(data & 0x3fff);
                g.cur.v = @intCast((data >> 16) & 0x3fff);
            },
            0x04 => g.vertex(data, true, true),
            0x05 => g.vertex(data, false, true),
            0x06, 0x07 => {
                g.reg[r] = data;
                g.loadClut(data);
            },
            0x0a => g.cur.f = @intCast(data >> 56),
            0x0c => g.vertex(data, true, false),
            0x0d => g.vertex(data, false, false),
            0x16, 0x17 => {
                const v = (g.reg[r - 0x10] & ~tex2_mask) | (data & tex2_mask);
                g.reg[r - 0x10] = v;
                g.loadClut(v);
            },
            r_prmodecont, r_dthe, r_colclamp, r_pabe, r_fba, 0x4b => g.reg[r] = data & 1,
            r_prmode => g.reg[r] = data & 0x7ff,
            r_trxdir => g.startTransfer(@intCast(data & 3)),
            0x54 => {
                g.hostWord(@truncate(data));
                g.hostWord(@truncate(data >> 32));
            },
            else => g.reg[r & 0x7f] = data,
        }
    }

    /// Takes a vertex with the current attributes.
    fn vertex(g: *Gs, data: u64, with_fog: bool, drawing: bool) void {
        var n = g.cur;
        n.x = @intCast(data & 0xffff);
        n.y = @intCast((data >> 16) & 0xffff);
        if (with_fog) {
            n.z = @as(u32, @truncate(data >> 32)) & 0xffffff;
            n.f = @intCast(data >> 56);
        } else {
            n.z = @truncate(data >> 32);
        }
        g.vert[g.order[3]] = n;
        g.pushVertex(drawing);
    }

    fn pushVertex(g: *Gs, drawing: bool) void {
        const kind: u32 = @intCast(g.reg[r_prim] & 7);
        const o = g.order;
        if (kind == prim_triangle_fan and g.count >= 3) {
            // the first vertex of a fan stays; the newest replaces the second
            g.order = .{ o[0], o[2], o[3], o[1] };
            g.count = 3;
        } else {
            g.order = .{ o[1], o[2], o[3], o[0] };
            if (g.count < 3) g.count += 1;
        }
        // the vertices that a primitive takes; a list starts again after it
        const need: u32 = switch (kind) {
            prim_point => 1,
            1, 2, prim_sprite => 2,
            3, 4, 5 => 3,
            else => 4,
        };
        if (g.count < need) return;
        if (!drawing) {
            // a vertex without the drawing kick still completes the vertices of a primitive of a list
            if (kind == prim_point or kind == prim_line or kind == prim_sprite or kind == prim_triangle) g.count = 0;
            return;
        }
        const attrs: u32 = @truncate(if (g.reg[r_prmodecont] != 0) g.reg[r_prim] else g.reg[r_prmode]);
        raster.draw(g, kind, attrs);
        switch (kind) {
            0, 1, 3, 6 => g.count = 0,
            4 => g.count = 2,
            else => {},
        }
    }

    // ---- transfers ----

    fn startTransfer(g: *Gs, direction: u32) void {
        g.reg[r_trxdir] = direction;
        g.trx_x = 0;
        g.trx_y = 0;
        g.acc = 0;
        g.acc_bits = 0;
        const r = g.reg[r_trxreg];
        g.trx_left = field(r, 0, 0xfff) * field(r, 32, 0xfff);
        if (direction == 2) g.localToLocal();
        if (direction >= 2) g.trx_left = 0;
    }

    /// Copies the rectangle in the order of DIR of TRXPOS, which matters when the source and the destination overlap.
    fn localToLocal(g: *Gs) void {
        const blt: BitBltBuf = @bitCast(g.reg[r_bitbltbuf]);
        const pos = g.reg[r_trxpos];
        const sx = field(pos, 0, 0x7ff);
        const sy = field(pos, 16, 0x7ff);
        const dx = field(pos, 32, 0x7ff);
        const dy = field(pos, 48, 0x7ff);
        const dir = field(pos, 59, 3);
        const w = field(g.reg[r_trxreg], 0, 0xfff);
        const h = field(g.reg[r_trxreg], 32, 0xfff);
        const sl = vram.layout(blt.spsm);
        const dl = vram.layout(blt.dpsm);
        const sp = sl.pagesInRow(blt.sbw);
        const dp = dl.pagesInRow(blt.dbw);
        for (0..h) |j_| {
            const j: u32 = @intCast(j_);
            const y = if (dir & 1 != 0) h - 1 - j else j;
            for (0..w) |i_| {
                const i: u32 = @intCast(i_);
                const x = if (dir & 2 != 0) w - 1 - i else i;
                const from = vram.unit(sl, blt.sbp, sp, (sx + x) & 0x7ff, (sy + y) & 0x7ff);
                const v = g.local.read(blt.spsm, from);
                const to = vram.unit(dl, blt.dbp, dp, (dx + x) & 0x7ff, (dy + y) & 0x7ff);
                g.local.write(blt.dpsm, to, v);
            }
        }
    }

    fn step(g: *Gs, w: u32) void {
        g.trx_left -= 1;
        g.trx_x += 1;
        if (g.trx_x >= w) {
            g.trx_x = 0;
            g.trx_y += 1;
        }
    }

    /// Receives 32 bits of image data for a host to local transfer.
    pub fn hostWord(g: *Gs, word: u32) void {
        if (g.reg[r_trxdir] != 0 or g.trx_left == 0) return;
        const blt: BitBltBuf = @bitCast(g.reg[r_bitbltbuf]);
        const psm: u32 = blt.dpsm;
        const size = vram.pixelBits(psm);
        const l = vram.layout(psm);
        const pages = l.pagesInRow(blt.dbw);
        const pos = g.reg[r_trxpos];
        const dx = field(pos, 32, 0x7ff);
        const dy = field(pos, 48, 0x7ff);
        const w = field(g.reg[r_trxreg], 0, 0xfff);
        const mask = (@as(u64, 1) << size) - 1;
        g.acc |= @as(u64, word) << @intCast(g.acc_bits);
        g.acc_bits += 32;
        while (g.acc_bits >= size and g.trx_left > 0) {
            const at = vram.unit(l, blt.dbp, pages, (dx + g.trx_x) & 0x7ff, (dy + g.trx_y) & 0x7ff);
            g.local.write(psm, at, @truncate(g.acc & mask));
            g.acc >>= size;
            g.acc_bits -= size;
            g.step(w);
        }
        if (g.trx_left == 0) {
            g.acc = 0;
            g.acc_bits = 0;
        }
    }

    /// Supplies 32 bits of a local to host transfer.
    pub fn readWord(g: *Gs) u32 {
        if (g.reg[r_trxdir] != 1) return 0;
        const blt: BitBltBuf = @bitCast(g.reg[r_bitbltbuf]);
        const psm: u32 = blt.spsm;
        const size = vram.pixelBits(psm);
        const l = vram.layout(psm);
        const pages = l.pagesInRow(blt.sbw);
        const pos = g.reg[r_trxpos];
        const sx = field(pos, 0, 0x7ff);
        const sy = field(pos, 16, 0x7ff);
        const w = field(g.reg[r_trxreg], 0, 0xfff);
        while (g.acc_bits < 32 and g.trx_left > 0) {
            const at = vram.unit(l, blt.sbp, pages, (sx + g.trx_x) & 0x7ff, (sy + g.trx_y) & 0x7ff);
            g.acc |= @as(u64, g.local.read(psm, at)) << @intCast(g.acc_bits);
            g.acc_bits += size;
            g.step(w);
        }
        const word: u32 = @truncate(g.acc);
        g.acc >>= 32;
        g.acc_bits -|= 32;
        return word;
    }

    // ---- CLUT ----

    /// Loads the CLUT buffer from local memory when CLD of a TEX0 or TEX2 write asks for it. The load is done for the indexed formats only.
    fn loadClut(g: *Gs, data: u64) void {
        const t: Tex0 = @bitCast(data);
        const psm: u32 = t.psm;
        if (!vram.isIndexed(psm)) return;
        const cbp: u32 = t.cbp;
        switch (t.cld) {
            1 => {},
            2 => g.cbp0 = cbp,
            3 => g.cbp1 = cbp,
            4 => {
                if (cbp == g.cbp0) return;
                g.cbp0 = cbp;
            },
            5 => {
                if (cbp == g.cbp1) return;
                g.cbp1 = cbp;
            },
            else => return,
        }
        const cpsm = t.clutFormat();
        const start = t.clutStart();
        const count: u32 = if (vram.pixelBits(psm) == 8) 256 else 16;
        const l = vram.layout(cpsm);
        const tc = g.reg[r_texclut];
        const pages = l.pagesInRow(if (t.csm) field(tc, 0, 63) else 1);
        const cou = field(tc, 6, 63) * 16;
        const cov = field(tc, 12, 0x3ff);
        g.clut_changes += 1;
        for (0..count) |i_| {
            const i: u32 = @intCast(i_);
            // CSM1 swaps bits 3 and 4 in the 16x16 image, which gives the 8x2 image for the first 16 entries
            const x = if (t.csm) cou + i else (i & 7) | ((i & 0x10) >> 1);
            const y = if (t.csm) cov else ((i & 0xe0) >> 4) | ((i >> 3) & 1);
            g.clut[(start + i) & 511] = g.local.read(cpsm, vram.unit(l, cbp, pages, x, y));
        }
    }

    /// Takes the quadwords of a PACKED tag whose descriptors are all RGBAQ, ST, UV, a vertex or NOP.
    pub fn packedRun(g: *Gs, src: []const u32, regs: u64, nreg: u32, first: u32) void {
        var index = first;
        var quads = std.mem.bytesAsSlice([4]u32, std.mem.sliceAsBytes(src));
        for (quads[0..]) |d| {
            const desc: u4 = @truncate(regs >> @intCast(index * 4));
            index += 1;
            if (index == nreg) index = 0;
            switch (desc) {
                1 => {
                    g.cur.r = @intCast(d[0] & 0xff);
                    g.cur.g = @intCast(d[1] & 0xff);
                    g.cur.b = @intCast(d[2] & 0xff);
                    g.cur.a = @intCast(d[3] & 0xff);
                },
                2 => {
                    g.cur.s = d[0];
                    g.cur.t = d[1];
                    g.cur.q = d[2];
                },
                3 => {
                    g.cur.u = @intCast(d[0] & 0x3fff);
                    g.cur.v = @intCast(d[1] & 0x3fff);
                },
                15 => {},
                else => {
                    const xy: u64 = (d[0] & 0xffff) | (d[1] << 16);
                    const drawing = desc < 6 and !bits.on(d[3], 15);
                    if (desc == 4 or desc == 12) {
                        const z = @as(u64, (d[2] >> 4) & 0xffffff) << 32;
                        const f = @as(u64, (d[3] >> 4) & 0xff) << 56;
                        g.vertex(xy | z | f, true, drawing);
                    } else {
                        g.vertex(xy | (@as(u64, d[2]) << 32), false, drawing);
                    }
                },
            }
        }
    }

    pub fn wordsIn(g: *Gs, src: []const u32) void {
        for (src) |w| g.hostWord(w);
    }

    /// The registers and the attributes of the next vertex.
    pub fn stateRegisters(g: *Gs, s: *State) void {
        for (state_regs) |r| s.int(&g.reg[r]);
        const c = &g.cur;
        s.ints(.{ &c.r, &c.g, &c.b, &c.a, &c.u, &c.v, &c.f, &g.count, &g.trx_x, &g.trx_y, &g.trx_left, &g.acc, &g.acc_bits });
        s.count(3);
        s.float(&c.q);
        s.float(&c.s);
        s.float(&c.t);
    }

    /// The contexts, the vertices, the local memory and the CLUT.
    pub fn stateMemory(g: *Gs, s: *State) void {
        for (0..2) |n| {
            s.count(12);
            for (context_regs) |r| s.int(&g.reg[r + n]);
        }
        if (s.loading) g.order = .{ 0, 1, 2, 3 };
        for (g.order) |k| g.vert[k].state(s);
        s.array(&g.local.mem);
        s.array(&g.clut);
        s.count(2);
        s.ints(.{ &g.cbp0, &g.cbp1 });
        if (s.loading) g.clut_changes += 1;
    }
};
