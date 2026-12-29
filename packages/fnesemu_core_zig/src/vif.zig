//! VIF0 and VIF1, which decode the commands of their DMA channels and FIFOs. What they do not model is described in vif.dart.

const std = @import("std");
const bits = @import("bits.zig");
const gif = @import("gif.zig");
const gspriv = @import("gspriv.zig");
const dmac = @import("dmac.zig");
const vus = @import("vus.zig");
const dev = @import("dev.zig");
const Machine = @import("machine.zig").Machine;
const State = @import("state.zig").State;
const Quad = @import("quad.zig").Quad;

const low = bits.low;
const on = bits.on;

const stat_vss = 0x100;
const stat_vfs = 0x200;
const stat_vis = 0x400;
const stat_int = 0x800;
const stat_er1 = 0x2000;
const stalls = 0x2700;
const held_room = 4096;

/// A VIF code, as its command byte and fields.
const Code = packed struct(u32) { imm: u16, num: u8, cmd: u7, interrupt: bool };

/// The bits of a vector of an UNPACK.
fn unpackBits(cmd: u32) u32 {
    if (cmd & 3 == 3) return 16;
    return (((cmd >> 2) & 3) + 1) * (@as(u32, 32) >> @intCast(cmd & 3));
}

/// One component of 32, 16 or 8 bits at a byte offset, sign-extended unless `plain`.
inline fn component(src: []const u8, at: usize, comptime width: u32, plain: bool) u32 {
    return switch (width) {
        32 => bits.load(u32, src, at),
        16 => if (plain) bits.load(u16, src, at) else low(u32, @as(i32, bits.load(i16, src, at))),
        else => if (plain) src[at] else low(u32, @as(i32, @as(i8, @bitCast(src[at])))),
    };
}

pub const Vif = struct {
    stat: u32 = 0,
    fbrst: u32 = 0,
    err: u32 = 0,
    mark: u32 = 0,
    code: u32 = 0,
    cl: u32 = 0,
    wl: u32 = 0,
    mode: u32 = 0,
    mask: u32 = 0,
    itops: u32 = 0,
    base: u32 = 0,
    ofst: u32 = 0,
    tops: u32 = 0,
    itop: u32 = 0,
    top: u32 = 0,
    fdr: bool = false,
    /// the VIF waits at FLUSHA
    waiting: bool = false,
    /// STP was written and the VIF stalls after the current code
    stop: bool = false,
    /// TOPS is BASE + OFST
    dbf: bool = false,
    row: [4]u32 = @splat(0),
    col: [4]u32 = @splat(0),
    left: u32 = 0,
    cmd: u32 = 0,
    num: u32 = 0,
    imm: u32 = 0,
    buf: [1024]u32 = @splat(0),
    count: u32 = 0,
    quad: [4]u32 = @splat(0),
    quad_count: u32 = 0,
    /// the bits of a vector of the last UNPACK
    bits_: u32 = 0,
    fifo: Quad = .{},
    /// the words that arrived while the VIF could not take them
    held: [held_room]u32 = @splat(0),
    held_at: u32 = 0,
    held_count: u32 = 0,

    pub fn state(v: *Vif, s: *State, name: []const u8) void {
        s.section(name);
        s.count(22);
        s.ints(.{ &v.stat, &v.fbrst, &v.err, &v.mark, &v.code, &v.cl, &v.wl, &v.mode, &v.mask, &v.itops, &v.base });
        s.ints(.{ &v.ofst, &v.tops, &v.itop, &v.top, &v.left, &v.cmd, &v.num, &v.imm, &v.count, &v.quad_count, &v.bits_ });
        s.flag(&v.fdr);
        s.flag(&v.waiting);
        s.flag(&v.stop);
        s.flag(&v.dbf);
        s.array(&v.row);
        s.array(&v.col);
        s.array(&v.buf);
        s.array(&v.quad);
        v.fifo.state(s);
        v.held_count = @intCast(s.length(v.held_count, held_room));
        for (0..v.held_count) |i| s.int(&v.held[(v.held_at + i) & (held_room - 1)]);
    }

    pub fn reset(v: *Vif) void {
        v.held_count = 0;
        v.waiting = false;
        v.stop = false;
        v.left = 0;
        v.count = 0;
        v.quad_count = 0;
        v.stat = 0;
        v.cl = 1;
        v.wl = 1;
        v.mode = 0;
    }

    fn hold(v: *Vif, w: u32) void {
        if (v.held_count == held_room) return;
        v.held[(v.held_at + v.held_count) & (held_room - 1)] = w;
        v.held_count += 1;
    }

    fn holdFirst(v: *Vif, w: u32) void {
        if (v.held_count == held_room) return;
        v.held_at = (v.held_at -% 1) & (held_room - 1);
        v.held[v.held_at] = w;
        v.held_count += 1;
    }

    pub fn canPut(v: *const Vif) bool {
        return !v.waiting and v.stat & stalls == 0;
    }

    fn direct(v: *const Vif) bool {
        return v.cmd == 0x50 or v.cmd == 0x51;
    }

    fn expect(v: *Vif, words: u32) void {
        v.left = words;
        v.count = 0;
        v.quad_count = 0;
    }

    fn vectors(v: *const Vif) u32 {
        return if (v.num == 0) 256 else v.num;
    }

    /// The vectors that read data; a filling write reads only the first CL of each WL.
    fn dataVectors(v: *const Vif) u32 {
        const n = v.vectors();
        if (v.cl >= v.wl) return n;
        return n / v.wl * v.cl + @min(n % v.wl, v.cl);
    }

    fn beginUnpack(v: *Vif) void {
        v.bits_ = unpackBits(v.cmd);
        v.expect((v.dataVectors() * v.bits_ + 31) >> 5);
    }

    /// The vectors or doublewords that UNPACK or MPG has not received yet.
    fn numLeft(v: *const Vif) u32 {
        if (v.left == 0) return 0;
        if (v.cmd == 0x4a) return ((v.left + 1) >> 1) & 0xff;
        if (v.cmd & 0x60 != 0x60 or v.bits_ == 0) return 0;
        return ((v.left * 32 + v.bits_ - 1) / v.bits_) & 0xff;
    }

    /// Writes the data of an UNPACK into the data memory of its VU.
    fn unpack(v: *Vif, src: []const u32, data: []u32, second: bool) void {
        const comps = ((v.cmd >> 2) & 3) + 1;
        const size = v.cmd & 3;
        const plain = v.imm & 0x4000 != 0;
        var addr = v.imm & 0x3ff;
        if (v.imm & 0x8000 != 0 and second) addr += v.tops;
        const masked = v.cmd & 16 != 0;
        const span = if (v.wl == 0) 1 else v.wl;
        const cycle = @max(v.cl, span);
        const filling = v.cl < span;
        const whole: u32 = @intCast(data.len / 4);
        var x: [4]u32 = @splat(0);
        var k: u32 = 0;
        const source = std.mem.sliceAsBytes(src);
        for (0..v.vectors()) |i_| {
            const i: u32 = @intCast(i_);
            const slot = i % span;
            const at = ((addr + i / span * cycle + slot) & (whole - 1)) * 4;
            const to = data[at..][0..4];
            const j: u5 = @intCast(@min(slot, 3));
            if (filling and slot >= v.cl) {
                for (to, 0..) |*t, c| {
                    const f = if (masked) v.maskField(j, c) else 0;
                    if (f == 1) t.* = v.row[c];
                    if (f == 2) t.* = v.col[j];
                }
                continue;
            }
            const n = k;
            k += 1;
            if (size == 3) {
                const raw = component(source, n * 2, 16, true);
                const value = if (plain) raw else low(u32, @as(i32, low(i16, raw)));
                for (0..3) |c| x[c] = ((value >> @intCast(5 * c)) & 31) << 3;
                x[3] = ((value >> 15) & 1) << 7;
            } else {
                const first = n * comps;
                for (0..4) |c| {
                    const e = if (comps == 1) first else first + c;
                    x[c] = if (c < comps or comps == 1) switch (size) {
                        0 => component(source, e * 4, 32, plain),
                        1 => component(source, e * 2, 16, plain),
                        else => component(source, e, 8, plain),
                    } else 0;
                }
            }
            for (to, x, 0..) |*t, value, c| {
                switch (if (masked) v.maskField(j, c) else 0) {
                    0 => {
                        var sum = value;
                        if (v.mode != 0) {
                            sum +%= v.row[c];
                            if (v.mode == 2) v.row[c] = sum;
                        }
                        t.* = sum;
                    },
                    1 => t.* = v.row[c],
                    2 => t.* = v.col[j],
                    else => {},
                }
            }
        }
    }

    fn maskField(v: *const Vif, j: u5, c: usize) u32 {
        return (v.mask >> @intCast(2 * (@as(u32, j) * 4 + @as(u32, @intCast(c))))) & 3;
    }

    fn read(v: *const Vif, offset: u32, limit: u32) u32 {
        const k = (offset >> 4) & 3;
        return switch (offset & 0xff0) {
            0x000 => v.stat | @intFromBool(v.left > 0) | (@as(u32, @intFromBool(v.waiting)) << 3) |
                (@as(u32, @intFromBool(v.dbf)) << 7) | (@as(u32, @intFromBool(v.fdr)) << 23) |
                (@min((v.held_count + 3) >> 2, limit) << 24),
            0x020 => v.err,
            0x030 => v.mark,
            0x040 => v.cl | (v.wl << 8),
            0x050 => v.mode,
            0x060 => v.numLeft(),
            0x070 => v.mask,
            0x080 => v.code,
            0x090 => v.itops,
            0x0a0 => v.base,
            0x0b0 => v.ofst,
            0x0c0 => v.tops,
            0x0d0 => v.itop,
            0x0e0 => v.top,
            0x100, 0x110, 0x120, 0x130 => v.row[k],
            0x200, 0x210, 0x220, 0x230 => v.col[k],
            else => 0,
        };
    }
};

pub fn put(m: *Machine, n: usize, q: [2]u64) void {
    const v = &m.vif[n];
    const words: [4]u32 = @bitCast(q);
    if (v.left >= 4 and v.canPut() and v.held_count == 0) {
        if (v.direct()) {
            if (v.quad_count == 0) {
                m.gif.sent[1].quad(q[0]);
                gif.sendQuad(m, 1, q);
                v.left -= 4;
                if (v.left == 0) done(m, n);
                return;
            }
        } else {
            v.buf[v.count..][0..4].* = words;
            v.count += 4;
            v.left -= 4;
            if (v.left == 0) {
                buffered(m, n);
                done(m, n);
            }
            return;
        }
    }
    for (words) |w| word(m, n, w);
}

pub fn putTag(m: *Machine, n: usize, high: u64) void {
    word(m, n, low(u32, high));
    word(m, n, low(u32, high >> 32));
}

/// Takes quadwords from memory. Returns how many; 0 when the next must go through `put`.
pub fn quads(m: *Machine, n: usize, src: []const u32) u32 {
    const v = &m.vif[n];
    if (src.len == 0 or !v.canPut() or v.held_count != 0) return 0;
    const end: u32 = @intCast(src.len);
    var pos: u32 = 0;
    while (pos < end) {
        if (!v.canPut() or v.held_count != 0) {
            while (pos & 3 != 0) : (pos += 1) v.hold(src[pos]);
            break;
        }
        const left = v.left;
        const avail = end - pos;
        if (left == 0) {
            const w = src[pos];
            pos += 1;
            if (w == 0 and v.stat & stat_int == 0 and !v.stop) {
                v.code = 0;
                v.imm = 0;
                v.num = 0;
                v.cmd = 0;
            } else {
                process(m, n, w);
            }
            continue;
        }
        if (v.direct()) {
            if (v.quad_count == 0 and left >= 4 and avail >= 4) {
                const count = @min(left, avail) >> 2;
                const part = src[pos..][0 .. count * 4];
                _ = m.gif.sent[1].follow(part, false);
                gif.send(m, 1, part);
                pos += count * 4;
                v.left = left - count * 4;
                if (v.left == 0) done(m, n);
            } else {
                pos += 1;
                process(m, n, src[pos - 1]);
            }
            continue;
        }
        if (v.count == 0 and avail >= left) {
            finish(m, n, src[pos..][0..left]);
            pos += left;
            v.left = 0;
            done(m, n);
            continue;
        }
        const take = @min(left, avail);
        @memcpy(v.buf[v.count..][0..take], src[pos..][0..take]);
        v.count += take;
        pos += take;
        v.left = left - take;
        if (v.left == 0) {
            buffered(m, n);
            done(m, n);
        }
    }
    return pos >> 2;
}

/// Continues after FLUSHA when PATH3 is idle.
pub fn resumeFlush(m: *Machine, n: usize) void {
    if (!m.vif[n].waiting or m.dma.gif_finishing) return;
    m.vif[n].waiting = false;
    drain(m, n);
}

fn drain(m: *Machine, n: usize) void {
    const v = &m.vif[n];
    while (v.held_count > 0 and v.canPut()) {
        const w = v.held[v.held_at];
        v.held_at = (v.held_at + 1) & (held_room - 1);
        v.held_count -= 1;
        process(m, n, w);
    }
}

fn word(m: *Machine, n: usize, w: u32) void {
    const v = &m.vif[n];
    if (!v.canPut() or v.held_count != 0) v.hold(w) else process(m, n, w);
}

fn process(m: *Machine, n: usize, w: u32) void {
    const v = &m.vif[n];
    if (v.left == 0) {
        if (v.stat & stat_int != 0 and (w >> 24) & 0x7f != 7) {
            // the code after an interrupt bit waits for STC
            v.stat |= stat_vis;
            v.holdFirst(w);
            return;
        }
        decode(m, n, w);
        if (v.left == 0) done(m, n);
        return;
    }
    if (v.direct()) {
        v.quad[v.quad_count] = w;
        v.quad_count += 1;
        if (v.quad_count == 4) {
            v.quad_count = 0;
            const q: [2]u64 = @bitCast(v.quad);
            m.gif.sent[1].quad(q[0]);
            gif.sendQuad(m, 1, q);
        }
    } else {
        v.buf[v.count] = w;
        v.count += 1;
    }
    v.left -= 1;
    if (v.left == 0) {
        buffered(m, n);
        done(m, n);
    }
}

/// Ends a code: raises its interrupt, and stalls for a STP.
fn done(m: *Machine, n: usize) void {
    const v = &m.vif[n];
    if (v.stop) {
        v.stop = false;
        v.stat |= stat_vss;
    }
    if (!on(v.code, 31) or v.err & 1 != 0) return;
    v.stat |= stat_int;
    m.intcRaise(dev.int_vif0 + @as(u5, @intCast(n)));
}

fn decode(m: *Machine, n: usize, w: u32) void {
    const v = &m.vif[n];
    const c: Code = @bitCast(w);
    const imm: u32 = c.imm;
    v.code = w;
    v.imm = imm;
    v.num = c.num;
    v.cmd = c.cmd;
    // VIF0 skips the codes that only VIF1 defines
    if (n == 0) switch (c.cmd) {
        0x02, 0x03, 0x06, 0x11, 0x13, 0x15, 0x50, 0x51 => return,
        else => {},
    };
    switch (c.cmd) {
        0x00, 0x10, 0x11 => {},
        0x01 => {
            v.cl = imm & 0xff;
            v.wl = imm >> 8;
        },
        0x04 => v.itops = imm & 0x3ff,
        0x05 => v.mode = imm & 3,
        0x07 => {
            v.mark = imm;
            v.stat |= 0x40;
        },
        0x14, 0x15 => program(m, n, imm),
        0x17 => program(m, n, vus.vu_continue),
        0x02 => {
            v.ofst = imm & 0x3ff;
            v.dbf = false;
            v.tops = v.base;
        },
        0x03 => v.base = imm & 0x3ff,
        0x06 => {
            m.gif.vif_mask = imm & 0x8000 != 0;
            gif.path3Resume(m);
        },
        0x13 => v.waiting = m.dma.gif_finishing,
        0x20 => v.expect(1),
        0x30, 0x31 => v.expect(4),
        0x4a => v.expect(v.vectors() * 2),
        0x50, 0x51 => v.expect((if (imm == 0) 65536 else imm) * 4),
        else => {
            // UNPACK formats 3, 7 and 11 are undefined
            if (c.cmd & 0x60 == 0x60 and c.cmd & 15 != 3 and c.cmd & 15 != 7 and c.cmd & 15 != 11) {
                v.beginUnpack();
            } else if (v.err & 4 == 0) {
                v.stat |= stat_er1;
            }
        },
    }
}

/// MSCAL, MSCALF and MSCNT.
fn program(m: *Machine, n: usize, address: u32) void {
    const v = &m.vif[n];
    if (n == 1) {
        v.top = v.tops;
        v.dbf = !v.dbf;
        v.tops = if (v.dbf) v.base + v.ofst else v.base;
    }
    v.itop = v.itops;
    if (n == 1) vus.startSecond(m, address) else vus.start(m, 0, address, v.top, v.itop);
}

/// Runs the code whose data is complete in `buf`.
fn buffered(m: *Machine, n: usize) void {
    finish(m, n, m.vif[n].buf[0..m.vif[n].count]);
}

/// Runs the code with its data.
fn finish(m: *Machine, n: usize, src: []const u32) void {
    const v = &m.vif[n];
    // the data of VIF1 is work of the drawing
    if (n == 1 and v.cmd != 0x20) m.delivery.work();
    switch (v.cmd) {
        0x20 => v.mask = src[0],
        0x30 => v.row = src[0..4].*,
        0x31 => v.col = src[0..4].*,
        0x4a => {
            const base = v.imm * 2;
            for (src, 0..) |w, k| m.vu[n].writeMicro(base + @as(u32, @intCast(k)), w);
        },
        0x50, 0x51 => {},
        else => v.unpack(src, m.vu[n].data, n == 1),
    }
}

pub fn write(m: *Machine, n: usize, offset: u32, value: u32) void {
    const v = &m.vif[n];
    const k = (offset >> 4) & 3;
    switch (offset & 0xff0) {
        0x000 => v.fdr = on(value, 23),
        0x010 => {
            if (on(value, 0)) v.reset();
            v.fbrst = value;
            if (on(value, 1)) v.stat |= stat_vfs;
            if (on(value, 2)) {
                if (v.left == 0) v.stat |= stat_vss else v.stop = true;
            }
            if (on(value, 3)) {
                v.stat &= ~@as(u32, 0x3f00);
                v.stop = false;
                drain(m, n);
                dmac.serviceChannel(m, dmac.vif0 + n);
            }
        },
        0x020 => v.err = value & 7,
        0x030 => {
            v.mark = value & 0xffff;
            v.stat &= ~@as(u32, 0x40);
        },
        0x100, 0x110, 0x120, 0x130 => {
            if (n == 1) gspriv.sync(m);
            v.row[k] = value;
        },
        0x200, 0x210, 0x220, 0x230 => {
            if (n == 1) gspriv.sync(m);
            v.col[k] = value;
        },
        else => {},
    }
}

/// The value of a register. The data of VIF1 has 16 quadwords of FIFO and that of VIF0 8.
pub fn read(m: *Machine, a: u32) u32 {
    const n: usize = @intFromBool(a >= 0x10003c00);
    // the drawing has the rows and the columns
    if (n == 1 and a & 0x300 != 0) gspriv.sync(m);
    return m.vif[n].read(a & 0x3ff, if (n == 0) 8 else 16);
}
