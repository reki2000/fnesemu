//! The IPU: decodes MPEG-1 and MPEG-2 using ISO/IEC 11172-2 and 13818-2. The sources of its behavior are named in ipu.dart. Commands wait for missing input and retry when it arrives: a step that runs out of data returns `error.Under`, and its effects on the stream are taken back.

const std = @import("std");
const bits = @import("bits.zig");
const dev = @import("dev.zig");
const dmac = @import("dmac.zig");
const vlc = @import("vlc.zig");
const tables = @import("ipu_tables.zig");
const Machine = @import("machine.zig").Machine;
const State = @import("state.zig").State;
const Quad = @import("quad.zig").Quad;

const on = bits.on;

const dct_end = 0xfe;
const dct_escape = 0xff;
const in_room = 65536;
const out_room = 524288;
const code_room = 409600;

/// The data does not reach to the end of the step.
const Under = error{Under};

pub const Ipu = struct {
    idp: u32 = 0,
    cbp: u32 = 0,
    picture: u32 = 0,
    command: u32 = 0,
    option: u32 = 0,
    result: u32 = 0,
    in_len: u32 = 0,
    bit: i64 = 0,
    step_bit: i64 = 0,
    want_quads: u32 = 0,
    read_high: u64 = 0,
    th0: i32 = 0,
    th1: i32 = 0,
    left: u32 = 0,
    qsc: u32 = 0,
    alternate: bool = false,
    vlc1: bool = false,
    nonlinear: bool = false,
    mpeg1: bool = false,
    ecd: bool = false,
    scd: bool = false,
    busy: bool = false,
    running: bool = false,
    idle: bool = true,
    skip: bool = false,
    /// the bits from `bit` that the last step ran out of data before
    stall: i64 = 0,
    need_end: i64 = 0,
    reach: i64 = 0,
    in_cap: u32 = 4096,
    dc: [3]i32 = @splat(0),
    intra_q: [64]u8 = @splat(0),
    inter_q: [64]u8 = @splat(0),
    vq: [16]u16 = @splat(0),
    block: [64]i32 = @splat(0),
    mb: [384]i16 = @splat(0),
    fifo: Quad = .{},
    pending: [256]u64 = @splat(0),
    pending_count: u32 = 0,
    out_at: u32 = 0,
    out_count: u32 = 0,
    input: [in_room + 16]u8 = @splat(0),
    out: [out_room]u64 = @splat(0),
    /// where the table of each kind of code starts, and the entries by the next bits
    table_at: [13]u32 = @splat(0),
    codes: [code_room]u32 = @splat(0),

    /// Makes the lookup tables of the codes.
    pub fn buildTables(x: *Ipu) void {
        var at: u32 = 0;
        for (&x.table_at, 0..) |*first, t| {
            first.* = at;
            const width = vlc.index_bits[t];
            for (vlc.from[t]..vlc.from[t + 1]) |i| {
                const e = vlc.entry[i];
                const n = @as(u32, 1) << @intCast(width - (e & 0xff));
                @memset(x.codes[at + vlc.at[i] ..][0..n], e);
            }
            at += @as(u32, 1) << @intCast(width);
        }
    }

    pub fn state(x: *Ipu, s: *State) void {
        s.section("ipu");
        s.count(15);
        s.ints(.{ &x.idp, &x.cbp, &x.picture, &x.command, &x.option, &x.result, &x.in_len, &x.bit, &x.step_bit, &x.want_quads, &x.read_high, &x.th0, &x.th1, &x.left, &x.qsc });
        for ([_]*bool{ &x.alternate, &x.vlc1, &x.nonlinear, &x.mpeg1, &x.ecd, &x.scd, &x.busy, &x.running, &x.idle, &x.skip }) |f| s.flag(f);
        x.in_len = @intCast(s.length(x.in_len, in_room));
        s.bytes(x.input[0..x.in_len]);
        if (s.loading) {
            x.in_cap = @max(x.in_len, 4096);
            x.stall = 0;
        }
        const n: u32 = @intCast(s.length(x.out_count, out_room));
        if (s.loading) {
            x.out_at = 0;
            x.out_count = n;
        }
        for (0..n) |i| s.int(&x.out[(x.out_at + i) & (out_room - 1)]);
        x.pending_count = @intCast(s.length(x.pending_count, x.pending.len));
        for (x.pending[0..x.pending_count]) |*v| s.int(v);
        x.fifo.state(s);
        s.array(&x.dc);
        s.array(&x.intra_q);
        s.array(&x.inter_q);
        s.array(&x.vq);
        s.array(&x.block);
        s.array(&x.mb);
    }

    fn clearInput(x: *Ipu) void {
        x.in_len = 0;
        x.bit = 0;
        x.want_quads = 0;
        x.stall = 0;
    }

    fn reset(x: *Ipu) void {
        x.clearInput();
        x.out_count = 0;
        x.pending_count = 0;
        x.busy = false;
        x.ecd = false;
        x.scd = false;
        x.cbp = 0;
        x.result = 0;
        x.idle = true;
    }

    /// the read position that the registers show
    fn shown(x: *const Ipu) i64 {
        return if (x.stall > 0 and x.reach > x.bit) x.reach else x.bit;
    }

    fn quads(x: *const Ipu) i64 {
        return @as(i64, x.in_len >> 4) - (x.shown() >> 7);
    }

    fn fp(x: *const Ipu) u32 {
        return @intCast(std.math.clamp(x.quads(), 0, 2));
    }

    fn ifc(x: *const Ipu) u32 {
        return @intCast(std.math.clamp(x.quads() - x.fp(), 0, 8));
    }

    fn ctrl(x: *const Ipu) u32 {
        var v = x.ifc() | (@as(u32, @min(x.out_count >> 1, 8)) << 4) | (x.cbp << 8) | (x.idp << 16) | (x.picture << 24);
        if (x.ecd) v |= 1 << 14;
        if (x.scd) v |= 1 << 15;
        if (x.alternate) v |= 1 << 20;
        if (x.vlc1) v |= 1 << 21;
        if (x.nonlinear) v |= 1 << 22;
        if (x.mpeg1) v |= 1 << 23;
        if (x.busy) v |= 1 << 31;
        return v;
    }

    pub fn canPut(x: *const Ipu) bool {
        return x.quads() < @max(x.want_quads, 10);
    }

    /// Takes a quadword into the input.
    pub fn put(x: *Ipu, q: [2]u64) void {
        if (x.in_len + 16 > x.in_cap) {
            x.compact();
            if (x.in_len + 16 > x.in_cap) {
                if (x.in_cap * 2 > in_room) return;
                x.in_cap *= 2;
            }
        }
        x.input[x.in_len..][0..16].* = @bitCast(q);
        x.in_len += 16;
    }

    /// Drops the consumed quadwords.
    fn compact(x: *Ipu) void {
        const from = if (x.running and x.step_bit < x.bit) x.step_bit else x.bit;
        const drop = (from >> 7) << 4;
        if (drop <= 0 or drop > x.in_len) return;
        const n: u32 = @intCast(drop);
        std.mem.copyForwards(u8, x.input[0 .. x.in_len - n], x.input[n..x.in_len]);
        x.in_len -= n;
        x.bit -= drop * 8;
        x.step_bit -= drop * 8;
        x.reach -= drop * 8;
    }

    pub fn pop(x: *Ipu) u64 {
        const v = x.out[x.out_at];
        x.out_at = (x.out_at + 1) & (out_room - 1);
        x.out_count -%= 1;
        return v;
    }

    fn available(x: *const Ipu) i64 {
        return @as(i64, x.in_len) * 8 - x.bit;
    }

    /// The next `n` (up to 32) bits; bits past the data read as 0.
    fn peek(x: *const Ipu, n: u32) u32 {
        const at: u64 = @intCast(x.bit >> 3);
        var v: u64 = 0;
        for (0..5) |i| v = (v << 8) | (if (at + i < x.in_len) x.input[at + i] else 0);
        const skip: u64 = @intCast(x.bit & 7);
        const rest: u6 = @intCast(40 - skip - n);
        return @intCast((v >> rest) & ((@as(u64, 1) << @intCast(n)) - 1));
    }

    fn resetDc(x: *Ipu) void {
        const v = @as(i32, 1) << @intCast(7 + (if (x.mpeg1) 0 else x.idp));
        x.dc = @splat(v);
    }

    fn emit(x: *Ipu, v: u64) void {
        x.pending[x.pending_count & 255] = v;
        x.pending_count += 1;
    }

    /// The 8x8 inverse DCT, rounded and saturated to -256..=255.
    fn idct(x: *Ipu) void {
        const flat = for (x.block[1..]) |v| {
            if (v != 0) break false;
        } else true;
        if (flat) {
            const v = clip9(@round(@as(f64, @floatFromInt(x.block[0])) / 8.0));
            x.block = @splat(v);
            return;
        }
        var t: [64]f64 = undefined;
        for (0..8) |v| {
            for (0..8) |col| {
                var s: f64 = 0.0;
                for (0..8) |u| {
                    const f = x.block[v * 8 + u];
                    if (f != 0) s += @as(f64, @floatFromInt(f)) * tables.basis[col * 8 + u];
                }
                t[v * 8 + col] = s;
            }
        }
        for (0..8) |col| {
            for (0..8) |y| {
                var s: f64 = 0.0;
                for (0..8) |v| s += t[v * 8 + col] * tables.basis[y * 8 + v];
                x.block[y * 8 + col] = clip9(@round(s));
            }
        }
    }

    /// Converts a macroblock of 8-bit Y, Cb and Cr to RGB32 or RGB16.
    fn convert(x: *Ipu, rgb16: bool, dither: bool, signed: bool) void {
        var word: u64 = 0;
        var used: u32 = 0;
        for (0..16) |y| {
            for (0..16) |col| {
                const c = (y >> 1) * 8 + (col >> 1);
                const l = (@as(i32, x.mb[y * 16 + col]) - 16) *% 76309;
                const cb = @as(i32, x.mb[256 + c]) - 128;
                const cr = @as(i32, x.mb[320 + c]) - 128;
                var r = clip8((l +% 104597 * cr + 0x8000) >> 16);
                var g = clip8((l -% 25675 * cb -% 53279 * cr + 0x8000) >> 16);
                var b = clip8((l +% 132201 * cb + 0x8000) >> 16);
                const alpha: u32 = if (r < x.th0 and g < x.th0 and b < x.th0) 0 else if (r < x.th1 and g < x.th1 and b < x.th1) 0x40 else 0x80;
                if (signed) {
                    r = (r - 128) & 0xff;
                    g = (g - 128) & 0xff;
                    b = (b - 128) & 0xff;
                }
                if (rgb16) {
                    const d = if (dither) tables.dither[(y & 3) * 4 + (col & 3)] else 0;
                    word |= @as(u64, toRgb16(r, g, b, alpha, d)) << @intCast(used);
                    used += 16;
                } else {
                    const rgba = @as(u32, @intCast(r)) | (@as(u32, @intCast(g)) << 8) | (@as(u32, @intCast(b)) << 16) | (alpha << 24);
                    word |= @as(u64, rgba) << @intCast(used);
                    used += 32;
                }
                if (used == 64) {
                    x.emit(word);
                    word = 0;
                    used = 0;
                }
            }
        }
    }

    /// The index of the closest color of the VQ table.
    fn nearest(x: *const Ipu, r: i32, g: i32, b: i32) u32 {
        var best: u32 = 0;
        var distance: i32 = 1 << 30;
        for (x.vq, 0..) |c, i| {
            const dr = @as(i32, c & 31) * 8 - r;
            const dg = @as(i32, (c >> 5) & 31) * 8 - g;
            const db = @as(i32, (c >> 10) & 31) * 8 - b;
            const d = dr * dr + dg * dg + db * db;
            if (d < distance) {
                distance = d;
                best = @intCast(i);
            }
        }
        return best;
    }
};

fn clip8(v: i32) i32 {
    return std.math.clamp(v, 0, 255);
}

fn clip9(v: f64) i32 {
    return @intFromFloat(std.math.clamp(v, -256.0, 255.0));
}

fn toRgb16(r: i32, g: i32, b: i32, alpha: u32, d: i32) u32 {
    const red: u32 = @intCast(clip8(r + d) >> 3);
    const green: u32 = @intCast(clip8(g + d) >> 3);
    const blue: u32 = @intCast(clip8(b + d) >> 3);
    return red | (green << 5) | (blue << 10) | @as(u32, if (alpha != 0) 0x8000 else 0);
}

// ---- registers ----

pub fn read(m: *Machine, a: u32, size: u32) u64 {
    service(m);
    const x = &m.ipu;
    const busy_bit: u64 = 1 << 63;
    return switch (a & 0xff) {
        0x00 => if (x.idle and !x.busy and x.available() >= 32)
            x.peek(32)
        else
            x.result | (if (size == 8 and x.busy) busy_bit else 0),
        0x04 => if (x.busy) 0x80000000 else 0,
        0x10 => x.ctrl(),
        0x20 => @as(u64, @intCast(x.shown() & 0x7f)) | (@as(u64, x.ifc()) << 8) | (@as(u64, x.fp()) << 16),
        0x30 => blk: {
            fill(m, 32);
            const ready = x.available() >= 32;
            break :blk x.peek(32) | (if (size == 8 and !ready) busy_bit else 0);
        },
        0x34 => if (x.available() >= 32) 0 else 0x80000000,
        else => 0,
    };
}

pub fn write(m: *Machine, a: u32, v: u32) void {
    const x = &m.ipu;
    switch (a & 0xff) {
        0x00 => start(m, v),
        0x10 => {
            if (on(v, 30)) {
                // a reset during a command raises the interrupt
                const was = x.busy;
                x.reset();
                if (was) m.intcRaise(dev.int_ipu);
            }
            x.idp = (v >> 16) & 3;
            x.alternate = on(v, 20);
            x.vlc1 = on(v, 21);
            x.nonlinear = on(v, 22);
            x.mpeg1 = on(v, 23);
            x.picture = (v >> 24) & 7;
        },
        else => {},
    }
}

pub fn readFifo(m: *Machine, a: u32) u64 {
    const x = &m.ipu;
    if (a & 8 != 0) return x.read_high;
    if (x.out_count == 0) {
        x.read_high = 0;
        return 0;
    }
    const low = x.pop();
    x.read_high = x.pop();
    return low;
}

pub fn writeFifo(m: *Machine, a: u32, size: u32, v: u64) void {
    if (a < 0x10007010) return;
    if (m.ipu.fifo.write(a, size, v)) {
        m.ipu.put(m.ipu.fifo.q);
        service(m);
    }
}

// ---- bit reader ----

/// Asks DMA for data until `n` bits are in the buffer.
fn fill(m: *Machine, n: i64) void {
    const x = &m.ipu;
    if (x.available() >= n) return;
    x.want_quads = @intCast(((x.bit + n + 127) >> 7) - (x.bit >> 7));
    dmac.serviceIpu(m);
    x.want_quads = 0;
}

/// Records how far a step that runs out of data wanted to read.
fn under(x: *Ipu, n: u32) Under {
    x.need_end = x.bit + n;
    x.reach = x.bit;
    return error.Under;
}

inline fn need(m: *Machine, n: u32) Under!void {
    const x = &m.ipu;
    if (x.available() >= n) return;
    fill(m, n);
    if (x.available() < n) return under(x, n);
}

fn take(m: *Machine, n: u32) Under!u32 {
    if (n == 0) return 0;
    try need(m, n);
    const v = m.ipu.peek(n);
    m.ipu.bit += n;
    return v;
}

fn discard(m: *Machine, n: u32) Under!void {
    try need(m, n);
    m.ipu.bit += n;
}

/// The entry of the next code of a table, or null when no code matches.
fn code(m: *Machine, table: u32) Under!?u32 {
    const x = &m.ipu;
    const width = vlc.index_bits[table];
    fill(m, width);
    const e = x.codes[x.table_at[table] + x.peek(width)];
    if (e == 0) {
        if (x.available() < width) return under(x, width);
        return null;
    }
    try discard(m, e & 0xff);
    return e;
}

// ---- commands ----

fn start(m: *Machine, v: u32) void {
    const x = &m.ipu;
    x.command = v >> 28;
    x.option = v & 0x0fffffff;
    x.busy = true;
    x.stall = 0;
    x.ecd = false;
    x.scd = false;
    x.idle = false;
    x.left = v & 0x7ff;
    x.qsc = (v >> 16) & 31;
    // IDEC and BDEC skip FB bits before their first step
    if (x.command == 1 or x.command == 2) x.skip = true;
    service(m);
}

fn drain(m: *Machine) void {
    if (m.ipu.out_count > 1) dmac.serviceIpu(m);
}

/// Runs the command as far as the data allows.
pub fn service(m: *Machine) void {
    const x = &m.ipu;
    if (!x.busy or x.running) {
        if (!x.busy) drain(m);
        return;
    }
    x.running = true;
    defer {
        x.running = false;
        drain(m);
    }
    if (x.stall > 0) {
        fill(m, x.stall);
        if (x.available() < x.stall) return;
        x.stall = 0;
    }
    while (x.busy) {
        x.step_bit = x.bit;
        const dc = x.dc;
        const skip = x.skip;
        const done = step(m) catch {
            x.stall = x.need_end - x.step_bit;
            x.bit = x.step_bit;
            x.dc = dc;
            x.skip = skip;
            x.pending_count = 0;
            return;
        };
        for (x.pending[0..x.pending_count]) |v| {
            x.out[(x.out_at + x.out_count) & (out_room - 1)] = v;
            x.out_count += 1;
        }
        x.pending_count = 0;
        if (done) {
            x.busy = false;
            m.intcRaise(dev.int_ipu);
        }
    }
}

/// One step of the command: a whole command, or one macroblock of IDEC, CSC and PACK. Returns true when the command is done.
fn step(m: *Machine) Under!bool {
    const x = &m.ipu;
    const option = x.option;
    const fb = option & 0x3f;
    switch (x.command) {
        0 => {
            x.clearInput();
            x.bit = option & 0x7f;
            x.idle = true;
        },
        1 => return idec(m),
        2 => try bdec(m),
        3 => {
            try discard(m, fb);
            try vdec(m);
        },
        4 => {
            try discard(m, fb);
            try need(m, 32);
            x.result = x.peek(32);
        },
        5 => {
            try discard(m, fb);
            const to = if (on(option, 27)) &x.inter_q else &x.intra_q;
            for (tables.zigzag) |pos| to[pos] = @intCast(try take(m, 8));
        },
        6 => for (&x.vq) |*color| {
            const low = try take(m, 8);
            const high = try take(m, 8);
            color.* = @intCast(low | (high << 8));
        },
        7 => return csc(m),
        8 => return pack(m),
        9 => {
            x.th0 = @intCast(option & 0x1ff);
            x.th1 = @intCast((option >> 16) & 0x1ff);
        },
        else => {},
    }
    return true;
}

fn vdec(m: *Machine) Under!void {
    const x = &m.ipu;
    const picture = if (x.picture == 0) 0 else if (x.picture > 4) 3 else x.picture - 1;
    const table: u32 = switch ((x.option >> 26) & 3) {
        0 => vlc.mbai,
        1 => vlc.mb_type + picture,
        2 => vlc.motion,
        else => vlc.dm,
    };
    const e = try code(m, table) orelse {
        x.ecd = true;
        x.result = 0;
        return;
    };
    x.result = ((e & 0xff) << 16) | (e >> 16);
}

// ---- macroblocks ----

/// BDEC: one macroblock as 16-bit values.
fn bdec(m: *Machine) Under!void {
    const x = &m.ipu;
    const option = x.option;
    if (x.skip) {
        try discard(m, option & 0x3f);
        x.skip = false;
    }
    if (on(option, 26)) x.resetDc();
    const intra = on(option, 27);
    var cbp: u32 = 0x3f;
    if (!intra) {
        const e = try code(m, vlc.cbp) orelse {
            x.ecd = true;
            return;
        };
        cbp = e >> 16;
    }
    x.cbp = cbp;
    try macroblock(m, intra, cbp, x.qsc, false);
    const words: [96]u64 = @bitCast(x.mb);
    for (words) |w| x.emit(w);
}

/// Decodes the coded blocks of a macroblock into `mb`: the luminance as a 16x16 raster, then Cb and Cr. With `field` the luminance blocks hold the two fields and are interleaved into frame lines.
fn macroblock(m: *Machine, intra: bool, cbp: u32, qsc: u32, field_dct: bool) Under!void {
    const x = &m.ipu;
    for (0..6) |b| {
        if (cbp & (@as(u32, 32) >> @intCast(b)) == 0) {
            x.block = @splat(0);
        } else {
            try decodeBlock(m, @intCast(b), intra, qsc);
            x.idct();
        }
        if (b < 4) {
            const x0 = (b & 1) * 8;
            for (0..8) |y| {
                const row = if (field_dct) (b >> 1) + y * 2 else (b >> 1) * 8 + y;
                for (x.mb[row * 16 + x0 ..][0..8], x.block[y * 8 ..][0..8]) |*to, v| to.* = @truncate(v);
            }
        } else {
            const base: usize = if (b == 4) 256 else 320;
            for (x.mb[base..][0..64], x.block) |*to, v| to.* = @truncate(v);
        }
    }
}

/// Decodes and dequantises block `b` into `block`.
fn decodeBlock(m: *Machine, b: u32, intra: bool, qsc: u32) Under!void {
    const x = &m.ipu;
    x.block = @splat(0);
    const mpeg1 = x.mpeg1;
    const alternate = x.alternate and !mpeg1;
    const scale: i32 = if (x.nonlinear and !mpeg1) tables.nonlinear[qsc & 31] else @as(i32, @intCast(qsc)) * 2;
    var i: u32 = 0;
    var sum: i32 = 0;
    if (intra) {
        const c = if (b < 4) 0 else b - 3;
        const e = try code(m, if (c == 0) vlc.dc_luma else vlc.dc_chroma) orelse {
            x.ecd = true;
            return;
        };
        const size = e >> 16;
        var diff: i32 = 0;
        if (size > 0) {
            diff = @intCast(try take(m, size));
            if (diff < @as(i32, 1) << @intCast(size - 1)) diff -= (@as(i32, 1) << @intCast(size)) - 1;
        }
        x.dc[c] +%= diff;
        sum = x.dc[c] *% (if (mpeg1) 8 else @as(i32, 8) >> @intCast(x.idp));
        x.block[0] = sum;
        i = 1;
    }
    const table: u32 = if (intra and x.vlc1 and !mpeg1) vlc.dct1 else vlc.dct0;
    var first = !intra;
    while (true) {
        const e = try code(m, if (first) vlc.dct0_first else table) orelse {
            x.ecd = true;
            break;
        };
        first = false;
        var run = (e >> 8) & 0xff;
        var level = bits.low(i32, e) >> 16;
        if (run == dct_end) break;
        if (run == dct_escape) {
            run = try take(m, 6);
            if (mpeg1) {
                level = @intCast(try take(m, 8));
                if (level == 0) {
                    level = @intCast(try take(m, 8));
                } else if (level == 0x80) {
                    level = @as(i32, @intCast(try take(m, 8))) - 256;
                } else if (level > 0x80) {
                    level -= 256;
                }
            } else {
                level = @intCast(try take(m, 12));
                if (level >= 0x800) level -= 0x1000;
            }
        }
        i += run;
        if (i > 63) {
            x.ecd = true;
            break;
        }
        const pos = if (alternate) tables.alternate[i] else tables.zigzag[i];
        i += 1;
        const q: i32 = if (intra) x.intra_q[pos] else x.inter_q[pos];
        const doubled = if (intra) 2 * level else 2 * level + @as(i32, if (level > 0) 1 else -1);
        var v = @divTrunc(doubled *% q *% scale, 32);
        if (mpeg1 and v & 1 == 0 and v != 0) v -= std.math.sign(v);
        v = std.math.clamp(v, -2048, 2047);
        x.block[pos] = v;
        sum +%= v;
    }
    // MPEG-2 mismatch control
    if (!mpeg1 and sum & 1 == 0) x.block[63] ^= 1;
}

/// One macroblock of an I-picture slice, converted to RGB. Returns true at the end of the slice.
fn idec(m: *Machine) Under!bool {
    const x = &m.ipu;
    const option = x.option;
    if (x.skip) {
        try discard(m, option & 0x3f);
        x.resetDc();
        x.skip = false;
    }
    // macroblock_address_increment with stuffing and escapes
    while (true) {
        const e = try code(m, vlc.mbai) orelse {
            x.ecd = true;
            return true;
        };
        if (e >> 16 < 0x22) break;
    }
    const kind = try code(m, vlc.mb_type) orelse {
        x.ecd = true;
        return true;
    };
    const field_dct = on(option, 24) and try take(m, 1) == 1;
    var qsc = x.qsc;
    if ((kind >> 16) & 16 != 0) qsc = try take(m, 5);
    try macroblock(m, true, 0x3f, qsc, field_dct);
    x.cbp = 0x3f;
    for (&x.mb) |*v| v.* = @intCast(clip8(v.*));
    x.convert(on(option, 27), on(option, 26), on(option, 25));
    // the slice ends at the next start code: 23 zero bits
    try need(m, 23);
    const ended = x.peek(23) == 0;
    if (ended) x.scd = true;
    x.qsc = qsc;
    return ended;
}

fn csc(m: *Machine) Under!bool {
    const x = &m.ipu;
    if (x.left == 0) return true;
    for (&x.mb) |*v| v.* = @intCast(try take(m, 8));
    x.convert(on(x.option, 27), on(x.option, 26), false);
    x.left -= 1;
    return x.left == 0;
}

/// PACK: a macroblock of RGB32 to RGB16 or to 4-bit indices of the VQ color table.
fn pack(m: *Machine) Under!bool {
    const x = &m.ipu;
    if (x.left == 0) return true;
    const rgb16 = on(x.option, 27);
    const dither = on(x.option, 26);
    var word: u64 = 0;
    var used: u32 = 0;
    for (0..256) |p| {
        const r: i32 = @intCast(try take(m, 8));
        const g: i32 = @intCast(try take(m, 8));
        const b: i32 = @intCast(try take(m, 8));
        const a = try take(m, 8);
        if (rgb16) {
            const d = if (dither) tables.dither[((p >> 4) & 3) * 4 + (p & 3)] else 0;
            word |= @as(u64, toRgb16(r, g, b, a, d)) << @intCast(used);
            used += 16;
        } else {
            word |= @as(u64, x.nearest(r, g, b)) << @intCast(used);
            used += 4;
        }
        if (used == 64) {
            x.emit(word);
            word = 0;
            used = 0;
        }
    }
    x.left -= 1;
    return x.left == 0;
}
