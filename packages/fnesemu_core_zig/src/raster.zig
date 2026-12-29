//! The rasterizer: takes one primitive at a time and runs the pixel pipeline.

const std = @import("std");
const libm = @import("libm.zig");
const bits = @import("bits.zig");
const vram = @import("vram.zig");
const gs_ = @import("gs.zig");
const Gs = gs_.Gs;
const Tex0 = gs_.Tex0;
const Vertex = gs_.Vertex;
const field = gs_.field;
const Layout = vram.Layout;
const RowUnits = vram.RowUnits;

const low = bits.low;
const on = bits.on;

const F2 = @Vector(2, f64);

/// The groups of texture formats. The pixel pipeline is compiled for each.
const Texture = enum { none, t32, t8, t4, any };

/// A wrap mode as (c & and) | or, limited to lo..=hi.
const Wrap = struct {
    and_: i32 = 0,
    or_: i32 = 0,
    lo: i32 = 0,
    hi: i32 = 0,

    fn make(mode: u32, size: i32, lo: i32, hi: i32) Wrap {
        return switch (mode) {
            0 => .{ .and_ = size - 1, .hi = size - 1 },
            1 => .{ .and_ = -1, .hi = size - 1 },
            2 => .{ .and_ = -1, .lo = lo, .hi = hi },
            else => .{ .and_ = lo, .or_ = hi, .hi = 0x7fffffff },
        };
    }

    inline fn apply(w: Wrap, c: i32) u32 {
        const v = (c & w.and_) | w.or_;
        // not std.math.clamp: a region clamp can have its limits the wrong way round
        return @intCast(if (v < w.lo) w.lo else if (v > w.hi) w.hi else v);
    }
};

/// The mipmap levels: base, pages in a row, and log2 of the size.
const Level = struct {
    tbp: u32 = 0,
    pages: u32 = 0,
    tw: u5 = 0,
    th: u5 = 0,
    width: i32 = 0,
    height: i32 = 0,
    /// the units before the texture, and those of a row of pages
    base: u32 = 0,
    stride: u32 = 0,
    wrap_u: Wrap = .{},
    wrap_v: Wrap = .{},

    /// Derives the values of level `n` that the sampling reads.
    fn finish(l: *Level, c: *const Context, n: u32) void {
        l.width = @as(i32, 1) << l.tw;
        l.height = @as(i32, 1) << l.th;
        l.base = (l.tbp * 64) << c.tlayout.unit_shift;
        l.stride = (l.pages * 2048) << c.tlayout.unit_shift;
        // the limits of the region clamp are those of level 0
        const su: u5 = if (c.wms == 2) @intCast(n) else 0;
        const sv: u5 = if (c.wmt == 2) @intCast(n) else 0;
        l.wrap_u = Wrap.make(c.wms, l.width, c.minu >> su, c.maxu >> su);
        l.wrap_v = Wrap.make(c.wmt, l.height, c.minv >> sv, c.maxv >> sv);
    }
};

/// The registers of a primitive, decoded.
const Context = struct {
    fbp: u32,
    fpsm: u32,
    fcolor: u32,
    fbmsk: u32,
    fba: bool,
    fpages: u32,
    flayout: Layout,
    /// the frame is of 32-bit words, whose bits outside of `fbits` stay
    fword: bool,
    fbits: u32,
    is16: bool,
    zbp: u32,
    zpsm: u32,
    zmsk: bool,
    zmax: i64,
    zpages: u32,
    zlayout: Layout,
    zword: bool,
    zbits: u32,
    /// the comparison GEQUAL or GREATER is made
    ztest: bool,
    zgreater: bool,
    ofx: i32,
    ofy: i32,
    sx0: i32,
    sx1: i32,
    sy0: i32,
    sy1: i32,
    ate: bool,
    atst: u32,
    aref: i32,
    afail: u32,
    date: bool,
    datm: bool,
    zte: bool,
    ztst: u32,
    tme: bool,
    fge: bool,
    abe: bool,
    fst: bool,
    iip: bool,
    pabe: bool,
    colclamp: bool,
    dthe: bool,
    dimx: u64,
    fog: [3]i32,
    blend_a: u32,
    blend_b: u32,
    blend_c: u32,
    blend_d: u32,
    fix: i32,
    /// (Cs - Cd) * C + Cd
    lerp_blend: bool,
    read_frame: bool,
    // texture
    tpsm: u32 = 0,
    tcolor: u32 = 0,
    tcc: bool = false,
    tfx: u32 = 0,
    tlayout: Layout = .{},
    wms: u32 = 0,
    wmt: u32 = 0,
    minu: i32 = 0,
    maxu: i32 = 0,
    minv: i32 = 0,
    maxv: i32 = 0,
    ta0: u8 = 0,
    ta1: u8 = 0,
    aem: bool = false,
    linear: bool = false,
    mipmap: bool = false,
    lcm: bool = false,
    mxl: u32 = 0,
    mmin: u32 = 0,
    lod_l: u5 = 0,
    lod_k: f64 = 0,
    level: [7]Level = @splat(.{}),
};

/// The values that are interpolated at a pixel.
const Frag = struct {
    z: i64 = 0,
    r: i32 = 0,
    g: i32 = 0,
    b: i32 = 0,
    a: i32 = 0,
    f: i32 = 0,
    s: f64 = 0,
    t: f64 = 0,
    q: f64 = 0,
    u: f64 = 0,
    v: f64 = 0,
};

/// Where the pixels of a row are in the frame and the depth buffer.
const PixelRow = struct { frame: RowUnits, depth: RowUnits, y: u32 };

inline fn float(v: anytype) f64 {
    return @floatFromInt(v);
}

inline fn int(comptime T: type, v: f64) T {
    return @intFromFloat(v);
}

inline fn floatBits(v: u32) f64 {
    return @as(f32, @bitCast(v));
}

inline fn clamp8(v: i32) i32 {
    return std.math.clamp(v, 0, 255);
}

inline fn floorInt(v: f64) i32 {
    return int(i32, @floor(v));
}

/// `v` limited to the range of the texel coordinates; NaN gives 0.
inline fn finite(v: f64) f64 {
    return if (std.math.isNan(v)) 0 else std.math.clamp(v, -32768.0, 32768.0);
}

fn lerpInt(a: i32, b: i32, t: f64) i32 {
    return int(i32, @round(float(a) + float(b - a) * t));
}

inline fn topLeft(dx: i32, dy: i32) bool {
    return (dy == 0 and dx > 0) or dy < 0;
}

/// Decodes a texel or CLUT entry of format `psm` into RGBA8888.
fn texelColor(c: *const Context, psm: u32, raw: u32) u32 {
    if (psm == vram.ct32) return raw;
    if (psm == vram.ct24) {
        const rgb = raw & 0xffffff;
        return rgb | (@as(u32, if (c.aem and rgb == 0) 0 else c.ta0) << 24);
    }
    const alpha: u8 = if (c.aem and raw & 0x7fff == 0) 0 else if (on(raw, 15)) c.ta1 else c.ta0;
    return bits.rgba5551(raw, alpha);
}

fn setup(g: *const Gs, n: u32, attrs: u32) Context {
    const reg = &g.reg;
    const frame = reg[gs_.r_frame + n];
    const fbw = field(frame, 16, 63);
    const fpsm = field(frame, 24, 63);
    const fcolor = vram.colorFormat(fpsm);
    const fbmsk: u32 = @truncate(frame >> 32);
    const t = reg[gs_.r_test + n];
    const tw: u32 = @truncate(t);
    const zbuf = reg[gs_.r_zbuf + n];
    const zpsm = 0x30 | field(zbuf, 24, 15);
    const flayout = vram.layout(fpsm);
    const zlayout = vram.layout(zpsm);
    const xy = reg[gs_.r_xyoffset + n];
    const sc = reg[gs_.r_scissor + n];
    const fog = reg[gs_.r_fogcol];
    const alpha = reg[gs_.r_alpha + n];
    const colclamp = reg[gs_.r_colclamp] != 0;
    const zte = on(tw, 16);
    const ztst = field(t, 17, 3);
    const date = on(tw, 14) and fcolor != vram.ct24;
    const blend_a = field(alpha, 0, 3);
    const blend_b = field(alpha, 2, 3);
    const blend_d = field(alpha, 6, 3);
    return .{
        .fbp = field(frame, 0, 0x1ff) * 32,
        .fpsm = fpsm,
        .fcolor = fcolor,
        .fbmsk = fbmsk,
        .fba = reg[gs_.r_fba + n] != 0,
        .fpages = flayout.pagesInRow(fbw),
        .flayout = flayout,
        .fword = fcolor == vram.ct32 or fcolor == vram.ct24,
        .fbits = if (fcolor == vram.ct24) 0xffffff else 0xffffffff,
        .is16 = fcolor == vram.ct16 or fcolor == vram.ct16s,
        .zbp = field(zbuf, 0, 0x1ff) * 32,
        .zpsm = zpsm,
        // a draw with ZTE=0, which the manual prohibits, writes no depth
        .zmsk = field(zbuf, 32, 1) != 0 or !zte,
        .zmax = switch (zpsm) {
            0x31 => 0xffffff,
            0x32, 0x3a => 0xffff,
            else => 0xffffffff,
        },
        .zpages = zlayout.pagesInRow(fbw),
        .zlayout = zlayout,
        .zword = zpsm == vram.z32 or zpsm == vram.z24,
        .zbits = if (zpsm == vram.z24) 0xffffff else 0xffffffff,
        .ztest = zte and ztst >= 2,
        .zgreater = ztst == 3,
        .ofx = @intCast(field(xy, 0, 0xffff)),
        .ofy = @intCast(field(xy, 32, 0xffff)),
        .sx0 = @intCast(field(sc, 0, 0x7ff)),
        .sx1 = @intCast(field(sc, 16, 0x7ff)),
        .sy0 = @intCast(field(sc, 32, 0x7ff)),
        .sy1 = @intCast(field(sc, 48, 0x7ff)),
        .ate = on(tw, 0),
        .atst = field(t, 1, 7),
        .aref = @intCast(field(t, 4, 0xff)),
        .afail = field(t, 12, 3),
        .date = date,
        .datm = on(tw, 15),
        .zte = zte,
        .ztst = ztst,
        .iip = on(attrs, 3),
        .tme = on(attrs, 4),
        .fge = on(attrs, 5),
        .abe = on(attrs, 6),
        .fst = on(attrs, 8),
        .pabe = reg[gs_.r_pabe] != 0,
        .colclamp = colclamp,
        .dthe = reg[gs_.r_dthe] != 0 and (fcolor == vram.ct16 or fcolor == vram.ct16s),
        .dimx = reg[gs_.r_dimx],
        .fog = .{ @intCast(field(fog, 0, 0xff)), @intCast(field(fog, 8, 0xff)), @intCast(field(fog, 16, 0xff)) },
        .blend_a = blend_a,
        .blend_b = blend_b,
        .blend_c = field(alpha, 4, 3),
        .blend_d = blend_d,
        .fix = @intCast(field(alpha, 32, 0xff)),
        .lerp_blend = blend_a == 0 and blend_b == 1 and blend_d == 1 and colclamp,
        .read_frame = date or fbmsk != 0,
    };
}

fn setupTexture(g: *Gs, c: *Context, n: u32) void {
    const t: Tex0 = @bitCast(g.reg[gs_.r_tex0 + n]);
    c.tpsm = t.psm;
    c.tcolor = vram.colorFormat(c.tpsm);
    c.tcc = t.tcc;
    c.tfx = t.tfx;
    c.tlayout = vram.layout(c.tpsm);
    const cl = g.reg[gs_.r_clamp + n];
    c.wms = field(cl, 0, 3);
    c.wmt = field(cl, 2, 3);
    c.minu = @intCast(field(cl, 4, 0x3ff));
    c.maxu = @intCast(field(cl, 14, 0x3ff));
    c.minv = @intCast(field(cl, 24, 0x3ff));
    c.maxv = @intCast(field(cl, 34, 0x3ff));
    const texa = g.reg[gs_.r_texa];
    c.ta0 = @intCast(field(texa, 0, 0xff));
    c.aem = field(texa, 15, 1) != 0;
    c.ta1 = @intCast(field(texa, 32, 0xff));
    if (vram.isIndexed(c.tpsm)) makePalette(g, c, t);
    // mipmapping
    const t1 = g.reg[gs_.r_tex1 + n];
    c.lcm = field(t1, 0, 1) != 0;
    c.mxl = @min(field(t1, 2, 7), 6);
    c.linear = field(t1, 5, 1) != 0;
    c.mmin = field(t1, 6, 7);
    c.lod_l = @intCast(field(t1, 19, 3));
    c.lod_k = float(low(i32, low(u32, t1 >> 32) << 20) >> 20) / 16.0;
    const min_linear = c.mmin == 1 or c.mmin >= 4;
    // the LOD matters when it changes the filter or the level
    c.mipmap = min_linear != c.linear or (c.mxl > 0 and c.mmin >= 2);
    // the size is at most 1024
    const tw: u32 = @min(t.tw, 10);
    const th: u32 = @min(t.th, 10);
    c.level[0] = .{ .tbp = t.tbp, .pages = c.tlayout.pagesInRow(t.tbw), .tw = @intCast(tw), .th = @intCast(th) };
    c.level[0].finish(c, 0);
    if (!c.mipmap or c.mxl == 0) return;
    const auto_base = field(t1, 9, 1) != 0;
    var tbw: u32 = t.tbw;
    for (1..c.mxl + 1) |i_| {
        const i: u32 = @intCast(i_);
        const p = c.level[i - 1];
        var l: Level = .{ .tw = @intCast(tw -| i), .th = @intCast(th -| i) };
        if (auto_base and i <= 3) {
            const size = ((@as(u32, 1) << (p.tw + p.th)) * vram.storageBits(c.tpsm)) >> 5;
            l.tbp = (p.tbp + (size >> 6)) & 0x3fff;
            tbw = if (tbw > 3) tbw >> 1 else 1;
        } else {
            const r = g.reg[(if (i <= 3) @as(u32, gs_.r_miptbp1) else gs_.r_miptbp2) + n];
            const f = r >> @intCast(((i - 1) % 3) * 20);
            l.tbp = @as(u32, @truncate(f)) & 0x3fff;
            tbw = field(f, 14, 63);
        }
        l.pages = c.tlayout.pagesInRow(tbw);
        l.finish(c, i);
        c.level[i] = l;
    }
}

/// Decodes the CLUT entries of the texture unless they are the last ones.
fn makePalette(g: *Gs, c: *const Context, t: Tex0) void {
    const psm = t.clutFormat();
    const start = t.clutStart();
    const count: u32 = if (vram.pixelBits(c.tpsm) == 8) 256 else 16;
    const source = psm | (start << 8) | (count << 20);
    const texa = g.reg[gs_.r_texa];
    if (g.pal_changes == g.clut_changes and g.pal_source == source and g.pal_texa == texa) return;
    g.pal_changes = g.clut_changes;
    g.pal_source = source;
    g.pal_texa = texa;
    for (0..count) |i| g.palette[i] = texelColor(c, psm, g.clut[(start + i) & 511]);
}

pub fn draw(g: *Gs, kind: u32, attrs: u32) void {
    const n = (attrs >> 9) & 1;
    var c = setup(g, n, attrs);
    if (c.zte and c.ztst == 0) return;
    if (!c.tme) return primitive(.none, g, &c, kind);
    setupTexture(g, &c, n);
    switch (c.tpsm) {
        vram.ct32 => primitive(.t32, g, &c, kind),
        vram.t8 => primitive(.t8, g, &c, kind),
        vram.t4 => primitive(.t4, g, &c, kind),
        else => primitive(.any, g, &c, kind),
    }
}

fn primitive(comptime tex: Texture, g: *Gs, c: *const Context, kind: u32) void {
    const v0 = g.vert[g.order[0]];
    const v1 = g.vert[g.order[1]];
    const v2 = g.vert[g.order[2]];
    switch (kind) {
        0 => point(tex, g, c, v2),
        1, 2 => line(tex, g, c, v1, v2),
        6 => sprite(tex, g, c, v1, v2),
        else => triangle(tex, g, c, v0, v1, v2),
    }
}

// ---- primitives ----

fn point(comptime tex: Texture, g: *Gs, c: *const Context, v: Vertex) void {
    const x = (v.x - c.ofx) >> 4;
    const y = (v.y - c.ofy) >> 4;
    if (x < c.sx0 or x > c.sx1 or y < c.sy0 or y > c.sy1) return;
    const f: Frag = .{
        .z = v.z,
        .r = v.r,
        .g = v.g,
        .b = v.b,
        .a = v.a,
        .f = v.f,
        .s = floatBits(v.s),
        .t = floatBits(v.t),
        .q = floatBits(v.q),
        .u = float(v.u) / 16.0,
        .v = float(v.v) / 16.0,
    };
    pixel(tex, g, c, pixelRow(c, @intCast(y)), @intCast(x), f);
}

fn line(comptime tex: Texture, g: *Gs, c: *const Context, a: Vertex, b: Vertex) void {
    const x0 = float(a.x - c.ofx) / 16.0;
    const y0 = float(a.y - c.ofy) / 16.0;
    const dx = float(b.x - c.ofx) / 16.0 - x0;
    const dy = float(b.y - c.ofy) / 16.0 - y0;
    const steps = int(i32, @ceil(@max(@abs(dx), @abs(dy))));
    const sa = floatBits(a.s);
    const ta = floatBits(a.t);
    const qa = floatBits(a.q);
    var i: i32 = 0;
    while (i < steps) : (i += 1) {
        const t = float(i) / float(steps);
        const x = floorInt(x0 + dx * t);
        const y = floorInt(y0 + dy * t);
        if (x < c.sx0 or x > c.sx1 or y < c.sy0 or y > c.sy1) continue;
        var f: Frag = .{
            .z = int(i64, @round(float(a.z) + (float(b.z) - float(a.z)) * t)),
            .r = b.r,
            .g = b.g,
            .b = b.b,
            .a = b.a,
            .f = lerpInt(a.f, b.f, t),
            .s = sa + (floatBits(b.s) - sa) * t,
            .t = ta + (floatBits(b.t) - ta) * t,
            .q = qa + (floatBits(b.q) - qa) * t,
            .u = (float(a.u) + float(b.u - a.u) * t) / 16.0,
            .v = (float(a.v) + float(b.v - a.v) * t) / 16.0,
        };
        if (c.iip) {
            f.r = lerpInt(a.r, b.r, t);
            f.g = lerpInt(a.g, b.g, t);
            f.b = lerpInt(a.b, b.b, t);
            f.a = lerpInt(a.a, b.a, t);
        }
        pixel(tex, g, c, pixelRow(c, @intCast(y)), @intCast(x), f);
    }
}

/// `a` is the upper left corner and `b` the lower right one.
fn sprite(comptime tex: Texture, g: *Gs, c: *const Context, a: Vertex, b: Vertex) void {
    const x0 = a.x - c.ofx;
    const y0 = a.y - c.ofy;
    const x1 = b.x - c.ofx;
    const y1 = b.y - c.ofy;
    const left = @min(x0, x1);
    const right = @max(x0, x1);
    const top = @min(y0, y1);
    const bottom = @max(y0, y1);
    if (left == right or top == bottom) return;
    const width = float(right - left);
    const height = float(bottom - top);
    // The GS samples a pixel at its integer coordinate: the sprite covers the pixels from the one at or after its left/top edge up to the one before its right/bottom edge.
    const px0: i32 = @max((left + 15) >> 4, c.sx0);
    const py0: i32 = @max((top + 15) >> 4, c.sy0);
    const px1: i32 = @min((right - 1) >> 4, c.sx1);
    const py1: i32 = @min((bottom - 1) >> 4, c.sy1);
    const sa = floatBits(a.s);
    const ta = floatBits(a.t);
    const ds = floatBits(b.s) - sa;
    const dt = floatBits(b.t) - ta;
    var f: Frag = .{ .z = b.z, .r = b.r, .g = b.g, .b = b.b, .a = b.a, .f = b.f, .q = floatBits(b.q) };
    var py = py0;
    while (py <= py1) : (py += 1) {
        const at = pixelRow(c, @intCast(py));
        if (c.tme) {
            const ty = float(py * 16 - top) / height;
            if (c.fst) {
                f.v = (float(a.v) + float(b.v - a.v) * ty) / 16.0;
            } else {
                f.t = ta + dt * ty;
            }
        }
        var px = px0;
        while (px <= px1) : (px += 1) {
            if (c.tme) {
                const tx = float(px * 16 - left) / width;
                if (c.fst) {
                    f.u = (float(a.u) + float(b.u - a.u) * tx) / 16.0;
                } else {
                    f.s = sa + ds * tx;
                }
            }
            pixel(tex, g, c, at, @intCast(px), f);
        }
    }
}

/// Limits the run of pixels `from`..=`to` to those where `e` + `d` * k is not negative. Returns false when none is left.
fn clipRun(e: i64, d: i64, from: *i64, to: *i64) bool {
    if (d == 0) return e >= 0;
    if (d > 0) {
        if (e < 0) from.* = @max(from.*, @divTrunc(d - 1 - e, d));
    } else {
        if (e < 0) return false;
        to.* = @min(to.*, @divTrunc(e, -d));
    }
    return from.* <= to.*;
}

fn pair(a: i32, b: i32) F2 {
    return .{ float(a), float(b) };
}

fn splat(v: f64) F2 {
    return @splat(v);
}

fn triangle(comptime tex: Texture, g: *Gs, c: *const Context, a: Vertex, v1: Vertex, v2: Vertex) void {
    const ax = a.x - c.ofx;
    const ay = a.y - c.ofy;
    // the products need more than 32 bits
    const turn = @as(i64, v1.x - a.x) * (v2.y - a.y) - @as(i64, v1.y - a.y) * (v2.x - a.x);
    if (turn == 0) return;
    // make the orientation positive by swapping the other two
    const vb = if (turn < 0) v2 else v1;
    const vc = if (turn < 0) v1 else v2;
    const bx = vb.x - c.ofx;
    const by = vb.y - c.ofy;
    const cx = vc.x - c.ofx;
    const cy = vc.y - c.ofy;
    const area: i64 = @intCast(@abs(turn));
    const min_x: i32 = @max(@min(ax, bx, cx) >> 4, c.sx0);
    const max_x: i32 = @min((@max(ax, bx, cx) + 15) >> 4, c.sx1);
    const min_y: i32 = @max(@min(ay, by, cy) >> 4, c.sy0);
    const max_y: i32 = @min((@max(ay, by, cy) + 15) >> 4, c.sy1);
    // An edge that is not a top or left one leaves out its points: its value 0 does not pass.
    const min_ab: i64 = @intFromBool(!topLeft(bx - ax, by - ay));
    const min_bc: i64 = @intFromBool(!topLeft(cx - bx, cy - by));
    const min_ca: i64 = @intFromBool(!topLeft(ax - cx, ay - cy));
    const inv = 1.0 / float(area);
    const d_ab = @as(i64, ay - by) * 16;
    const d_bc = @as(i64, by - cy) * 16;
    const d_ca = @as(i64, cy - ay) * 16;
    const need_stq = c.tme and !c.fst;
    const sa = floatBits(a.s);
    const sb = floatBits(vb.s);
    const sc = floatBits(vc.s);
    const ta = floatBits(a.t);
    const tb = floatBits(vb.t);
    const tc = floatBits(vc.t);
    const qa = floatBits(a.q);
    const qb = floatBits(vb.q);
    const qc = floatBits(vc.q);
    var f: Frag = .{ .r = v2.r, .g = v2.g, .b = v2.b, .a = v2.a, .q = 1 };
    const az = float(a.z);
    const bz = float(vb.z);
    const cz = float(vc.z);
    // the values of a vertex by pairs, as the vectors take them
    const a_rg = pair(a.r, a.g);
    const b_rg = pair(vb.r, vb.g);
    const c_rg = pair(vc.r, vc.g);
    const a_ba = pair(a.b, a.a);
    const b_ba = pair(vb.b, vb.a);
    const c_ba = pair(vc.b, vc.a);
    const half = splat(0.5);
    var py = min_y;
    while (py <= max_y) : (py += 1) {
        // the pixel's integer coordinate is its sample point
        const qy = py * 16;
        const qx = min_x * 16;
        const eab0 = @as(i64, bx - ax) * (qy - ay) - @as(i64, by - ay) * (qx - ax) - min_ab;
        const ebc0 = @as(i64, cx - bx) * (qy - by) - @as(i64, cy - by) * (qx - bx) - min_bc;
        const eca0 = @as(i64, ax - cx) * (qy - cy) - @as(i64, ay - cy) * (qx - cx) - min_ca;
        // The pixels inside are one run: each edge gives it a first or a last pixel.
        var from: i64 = 0;
        var to: i64 = max_x - min_x;
        if (!clipRun(eab0, d_ab, &from, &to)) continue;
        if (!clipRun(ebc0, d_bc, &from, &to)) continue;
        if (!clipRun(eca0, d_ca, &from, &to)) continue;
        var eab = eab0 + min_ab + d_ab * from;
        var ebc = ebc0 + min_bc + d_bc * from;
        var eca = eca0 + min_ca + d_ca * from;
        const at = pixelRow(c, @intCast(py));
        var k = from;
        while (k <= to) : (k += 1) {
            const x: u32 = @intCast(min_x + k);
            const wa = float(ebc) * inv;
            const wb = float(eca) * inv;
            const wc = float(eab) * inv;
            eab += d_ab;
            ebc += d_bc;
            eca += d_ca;
            f.z = int(i64, az * wa + bz * wb + cz * wc + 0.5);
            // the depth test needs no other value, so it comes first
            if (c.ztest and !depthPasses(g, c, at, x, f.z)) continue;
            if (c.iip) {
                const rg = a_rg * splat(wa) + b_rg * splat(wb) + c_rg * splat(wc) + half;
                const ba = a_ba * splat(wa) + b_ba * splat(wb) + c_ba * splat(wc) + half;
                f.r = int(i32, rg[0]);
                f.g = int(i32, rg[1]);
                f.b = int(i32, ba[0]);
                f.a = int(i32, ba[1]);
            }
            if (c.fge) f.f = int(i32, float(a.f) * wa + float(vb.f) * wb + float(vc.f) * wc + 0.5);
            if (tex != .none) {
                if (need_stq) {
                    f.s = sa * wa + sb * wb + sc * wc;
                    f.t = ta * wa + tb * wb + tc * wc;
                    f.q = qa * wa + qb * wb + qc * wc;
                } else {
                    f.u = (float(a.u) * wa + float(vb.u) * wb + float(vc.u) * wc) / 16.0;
                    f.v = (float(a.v) * wa + float(vb.v) * wb + float(vc.v) * wc) / 16.0;
                }
            }
            shade(tex, g, c, at, x, f);
        }
    }
}

// ---- pixel pipeline ----

inline fn pixelRow(c: *const Context, y: u32) PixelRow {
    return .{
        .frame = vram.row(c.flayout, c.fbp, c.fpages, y),
        .depth = vram.row(c.zlayout, c.zbp, c.zpages, y),
        .y = y,
    };
}

inline fn clampDepth(c: *const Context, z: i64) u32 {
    return @intCast(std.math.clamp(z, 0, c.zmax));
}

fn depthPasses(g: *const Gs, c: *const Context, at: PixelRow, x: u32, z: i64) bool {
    const old = if (c.zword)
        g.local.word(vram.unit32(at.depth, x)) & c.zbits
    else
        g.local.read(c.zpsm, vram.unitIn(c.zlayout, at.depth, x));
    const v = clampDepth(c, z);
    return if (c.zgreater) v > old else v >= old;
}

fn pixel(comptime tex: Texture, g: *Gs, c: *const Context, at: PixelRow, x: u32, p: Frag) void {
    if (c.ztest and !depthPasses(g, c, at, x, p.z)) return;
    shade(tex, g, c, at, x, p);
}

fn alphaPasses(c: *const Context, a: i32) bool {
    return switch (c.atst) {
        0 => false,
        1 => true,
        2 => a < c.aref,
        3 => a <= c.aref,
        4 => a == c.aref,
        5 => a >= c.aref,
        6 => a > c.aref,
        else => a != c.aref,
    };
}

fn blend(c: *const Context, cs: i32, cd: i32, coef: i32) i32 {
    const pa: i32 = if (c.blend_a == 0) cs else if (c.blend_a == 1) cd else 0;
    const pb: i32 = if (c.blend_b == 0) cs else if (c.blend_b == 1) cd else 0;
    const pd: i32 = if (c.blend_d == 0) cs else if (c.blend_d == 1) cd else 0;
    const v = (((pa - pb) * coef) >> 7) + pd;
    return if (c.colclamp) clamp8(v) else v & 0xff;
}

/// Colors and writes a pixel that has passed the depth test.
fn shade(comptime tex: Texture, g: *Gs, c: *const Context, at: PixelRow, x: u32, p: Frag) void {
    var rgb = [3]i32{ p.r, p.g, p.b };
    var a = p.a;
    if (tex != .none) {
        const texel: [4]u8 = @bitCast(sample(tex, g, c, p));
        const ta: i32 = texel[3];
        if (c.tfx == 1) {
            for (&rgb, texel[0..3]) |*v, t| v.* = t;
            if (c.tcc) a = ta;
        } else {
            const add: i32 = if (c.tfx >= 2) a else 0;
            for (&rgb, texel[0..3]) |*v, t| v.* = clamp8(((@as(i32, t) * v.*) >> 7) + add);
            if (c.tcc) a = switch (c.tfx) {
                0 => clamp8((ta * a) >> 7),
                2 => clamp8(ta + a),
                else => ta,
            };
        }
    }
    if (c.fge) {
        for (&rgb, c.fog) |*v, fog| v.* = (p.f * v.* + (255 - p.f) * fog) >> 8;
    }
    var write_color = true;
    var write_z = !c.zmsk;
    var keep_alpha = false;
    if (c.ate and !alphaPasses(c, a)) {
        switch (c.afail) {
            0 => return,
            1 => write_z = false,
            2 => write_color = false,
            else => {
                write_z = false;
                keep_alpha = true;
            },
        }
    }
    const fi = if (c.fword) vram.unit32(at.frame, x) else vram.unitIn(c.flayout, at.frame, x);
    const blending = c.abe and (!c.pabe or a & 0x80 != 0);
    // the read stays ahead of the depth write, as the frame and depth buffers can share memory
    const old: u32 = if (!(blending or c.read_frame or keep_alpha))
        0
    else if (c.fword)
        g.local.word(fi) & c.fbits
    else
        g.local.read(c.fpsm, fi);
    if (c.date) {
        const bit = on(old, if (c.is16) 15 else 31);
        if (bit != c.datm) return;
    }
    if (write_z) {
        const z = clampDepth(c, p.z);
        if (c.zword) {
            const zi = vram.unit32(at.depth, x);
            if (c.zbits == 0xffffffff) g.local.setWord(zi, z) else g.local.merge(zi, c.zbits, z);
        } else {
            g.local.write(c.zpsm, vram.unitIn(c.zlayout, at.depth, x), z);
        }
    }
    if (!write_color) return;
    if (blending) {
        var d: [3]i32 = undefined;
        var da: i32 = undefined;
        if (c.is16) {
            for (&d, 0..) |*v, k| v.* = @intCast(((old >> @intCast(5 * k)) & 31) << 3);
            da = if (on(old, 15)) 0x80 else 0;
        } else {
            const o: [4]u8 = @bitCast(old);
            for (&d, o[0..3]) |*v, b| v.* = b;
            da = if (c.fcolor == vram.ct24) 0x80 else o[3];
        }
        const coef = if (c.blend_c == 0) a else if (c.blend_c == 1) da else c.fix;
        for (&rgb, d) |*v, cd| {
            v.* = if (c.lerp_blend) clamp8((((v.* - cd) * coef) >> 7) + cd) else blend(c, v.*, cd, coef);
        }
    }
    if (c.dthe) {
        // a signed 3-bit entry of the 4x4 matrix
        const d: i32 = low(i3, c.dimx >> @intCast((at.y & 3) * 16 + (x & 3) * 4));
        for (&rgb) |*v| v.* = if (c.colclamp) clamp8(v.* + d) else (v.* + d) & 0xff;
    }
    const r8 = low(u32, rgb[0]) & 0xff;
    const g8 = low(u32, rgb[1]) & 0xff;
    const b8 = low(u32, rgb[2]) & 0xff;
    const a8 = low(u32, a) & 0xff;
    var packed_ = r8 | (g8 << 8) | (b8 << 16);
    var mask = c.fbmsk;
    if (c.is16) {
        packed_ = (r8 >> 3) | ((g8 >> 3) << 5) | ((b8 >> 3) << 10) | ((a8 >> 7) << 15);
        if (c.fba) packed_ |= 0x8000;
        if (keep_alpha) mask |= 0x8000;
    } else if (c.fcolor != vram.ct24) {
        packed_ |= a8 << 24;
        if (c.fba) packed_ |= 0x80000000;
        if (keep_alpha) mask |= 0xff000000;
    }
    const merged = (old & mask) | (packed_ & ~mask);
    if (c.fword and c.fbits == 0xffffffff) g.local.setWord(fi, merged) else g.local.write(c.fpsm, fi, merged);
}

// ---- texturing ----

fn sample(comptime tex: Texture, g: *const Gs, c: *const Context, p: Frag) u32 {
    var u = p.u;
    var v = p.v;
    if (!c.fst) {
        const q = if (p.q == 0) 1.0 else p.q;
        u = finite(p.s / q * float(c.level[0].width));
        v = finite(p.t / q * float(c.level[0].height));
    }
    if (c.mipmap) return sampleMipmap(tex, g, c, u, v, p.q);
    return sampleLevel(tex, g, c, 0, u, v, c.linear);
}

/// The channels at `shift` and 8 bits above it of a texel.
inline fn channels(v: u32, shift: u5) F2 {
    return .{ float((v >> shift) & 0xff), float((v >> (shift + 8)) & 0xff) };
}

fn mix(t: [4]u32, shift: u5, fu: f64, fv: f64) u32 {
    const top = channels(t[0], shift) * splat(1 - fu) + channels(t[1], shift) * splat(fu);
    const bottom = channels(t[2], shift) * splat(1 - fu) + channels(t[3], shift) * splat(fu);
    const v = top * splat(1 - fv) + bottom * splat(fv) + splat(0.5);
    return (int(u32, v[0]) | (int(u32, v[1]) << 8)) << shift;
}

/// The bilinear mix of four RGBA texels.
fn bilinear(t: [4]u32, fu: f64, fv: f64) u32 {
    return mix(t, 0, fu, fv) | mix(t, 16, fu, fv);
}

/// The texel at (u, v) of level 0 with the LOD of TEX1.
fn sampleMipmap(comptime tex: Texture, g: *const Gs, c: *const Context, u: f64, v: f64, q: f64) u32 {
    var lod = c.lod_k;
    // UV coordinates carry no Q, so their LOD is K
    const aq = if (c.fst) 1.0 else @abs(q);
    if (!c.lcm and aq != 0) lod = -libm.log(aq) / std.math.ln2 * float(@as(i32, 1) << c.lod_l) + c.lod_k;
    if (lod <= 0) return sampleLevel(tex, g, c, 0, u, v, c.linear);
    const linear = c.mmin == 1 or c.mmin >= 4;
    if (c.mmin < 2 or c.mxl == 0) return sampleLevel(tex, g, c, 0, u, v, linear);
    const top = @min(lod, float(c.mxl));
    if (c.mmin != 3 and c.mmin != 5) return sampleLevel(tex, g, c, int(u32, top + 0.5), u, v, linear);
    const n = int(u32, top);
    const c0 = sampleLevel(tex, g, c, n, u, v, linear);
    const frac = top - float(n);
    if (frac == 0 or n >= c.mxl) return c0;
    const c1 = sampleLevel(tex, g, c, n + 1, u, v, linear);
    return bilinear(.{ c0, c1, c0, c1 }, frac, 0);
}

/// Samples level `n` at the level 0 coordinates (u0, v0).
fn sampleLevel(comptime tex: Texture, g: *const Gs, c: *const Context, n: u32, u_0: f64, v_0: f64, linear: bool) u32 {
    var u = u_0;
    var v = v_0;
    if (n != 0) {
        const scale = 1.0 / float(@as(i32, 1) << @intCast(n));
        u *= scale;
        v *= scale;
    }
    const l = &c.level[n];
    if (!linear) {
        const r = texelRow(tex, c, l, l.wrap_v.apply(floorInt(v)));
        return texelAt(tex, g, c, r, l.wrap_u.apply(floorInt(u)));
    }
    const ui = floorInt(u - 0.5);
    const vi = floorInt(v - 0.5);
    const fu = u - 0.5 - float(ui);
    const fv = v - 0.5 - float(vi);
    const ua = l.wrap_u.apply(ui);
    const ub = l.wrap_u.apply(ui + 1);
    const ra = texelRow(tex, c, l, l.wrap_v.apply(vi));
    const rb = texelRow(tex, c, l, l.wrap_v.apply(vi + 1));
    const t = [4]u32{
        texelAt(tex, g, c, ra, ua),
        texelAt(tex, g, c, ra, ub),
        texelAt(tex, g, c, rb, ua),
        texelAt(tex, g, c, rb, ub),
    };
    // equal texels mix to the same texel within the rounding
    if (t[0] == t[1] and t[0] == t[2] and t[0] == t[3]) return t[0];
    return bilinear(t, fu, fv);
}

/// log2 of the page size and of the units in a word, which are constants of the group but for `any`.
inline fn shape(comptime tex: Texture, c: *const Context) struct { x: u5, y: u5, unit: u5 } {
    return switch (tex) {
        .none, .t32 => .{ .x = 6, .y = 5, .unit = 0 },
        .t8 => .{ .x = 7, .y = 6, .unit = 2 },
        .t4 => .{ .x = 7, .y = 7, .unit = 3 },
        .any => .{ .x = c.tlayout.x_bits, .y = c.tlayout.y_bits, .unit = c.tlayout.unit_shift },
    };
}

inline fn texelRow(comptime tex: Texture, c: *const Context, l: *const Level, v: u32) RowUnits {
    const s = shape(tex, c);
    return .{
        .base = l.base + (v >> s.y) * l.stride,
        .table = c.tlayout.table + ((v & ((@as(u32, 1) << s.y) - 1)) << s.x),
    };
}

/// The texel `u` of the row `r` in RGBA8888.
inline fn texelAt(comptime tex: Texture, g: *const Gs, c: *const Context, r: RowUnits, u: u32) u32 {
    const s = shape(tex, c);
    const unit = r.base + ((u >> s.x) << (11 + s.unit)) + vram.table[r.table + (u & ((@as(u32, 1) << s.x) - 1))];
    return switch (tex) {
        .none => 0,
        .t32 => g.local.word(unit),
        .t8 => g.palette[g.local.read(vram.t8, unit)],
        .t4 => g.palette[g.local.read(vram.t4, unit)],
        .any => blk: {
            const raw = g.local.read(c.tpsm, unit);
            break :blk if (vram.isIndexed(c.tpsm)) g.palette[raw & 255] else texelColor(c, c.tcolor, raw);
        },
    };
}
