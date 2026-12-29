//! The GIF: three paths that each parse their own stream of GIF tags and write to the GS. They are not arbitrated. PATH3 has the FIFO of 16 quadwords.

const std = @import("std");
const bits = @import("bits.zig");
const gspriv = @import("gspriv.zig");
const dmac = @import("dmac.zig");
const Machine = @import("machine.zig").Machine;
const State = @import("state.zig").State;
const Quad = @import("quad.zig").Quad;

const low = bits.low;

const Format = enum(u2) { packed_, reglist, image, image3 };

const Path = struct {
    regs: u64 = 0,
    loops: u32 = 0,
    flg: u32 = 0,
    nreg: u32 = 0,
    index: u32 = 0,
    left: u32 = 0,
    last_eop: bool = true,
    /// whether `Gs.packedRun` takes the descriptors of the tag
    takes_run: bool = false,

    fn state(p: *Path, s: *State) void {
        s.count(6);
        s.ints(.{ &p.loops, &p.flg, &p.nreg, &p.regs, &p.index, &p.left });
        s.flag(&p.last_eop);
        if (s.loading) p.takes_run = runTaken(p.regs, p.nreg);
    }

    fn loopsLeft(p: *const Path) u32 {
        if (p.left == 0) return 0;
        return if (p.flg <= 1) (p.left + p.nreg - 1) / p.nreg else p.left;
    }

    /// Whether `Gs.packedRun` takes what the packet still has.
    fn runs(p: *const Path) bool {
        return p.left > 0 and p.takes_run;
    }

    /// Starts a packet of `loops` loops, which is not 0.
    fn open(p: *Path, flg: u32, nreg: u32, regs: u64) void {
        p.flg = flg;
        p.nreg = nreg;
        p.regs = regs;
        p.index = 0;
        p.takes_run = flg == 0 and runTaken(regs, nreg);
        p.left = if (flg <= 1) p.loops * nreg else p.loops;
    }

    /// Goes on by `run` registers.
    fn advance(p: *Path, run: u32) void {
        p.index = (p.index + run) % p.nreg;
        p.left -= run;
    }

    /// The descriptor of the next register.
    fn next(p: *Path) u4 {
        const d: u4 = @truncate(p.regs >> @intCast(p.index * 4));
        p.index += 1;
        if (p.index == p.nreg) p.index = 0;
        p.left -= 1;
        return d;
    }
};

/// Whether every register of a PACKED tag is RGBAQ, ST, UV, a vertex or NOP.
fn runTaken(regs: u64, nreg: u32) bool {
    for (0..nreg) |i| {
        const d = (regs >> @intCast(i * 4)) & 15;
        switch (d) {
            1...5, 12, 13, 15 => {},
            else => return false,
        }
    }
    return true;
}

/// The place in the packets of a path, as the sender follows it before the path has taken them.
pub const Sent = struct {
    /// the quadwords that the packet still has, and whether it is the last one
    left: u32 = 0,
    last: bool = true,

    /// Follows up to `src.len / 4` quadwords. With `one`, it stops at the end of the last packet.
    pub fn follow(sent: *Sent, src: []const u32, one: bool) u32 {
        const quads: u32 = @intCast(src.len / 4);
        var n: u32 = 0;
        while (n < quads) {
            if (sent.left > 0) {
                const run = @min(sent.left, quads - n);
                sent.left -= run;
                n += run;
                continue;
            }
            if (one and sent.last) break;
            sent.tag(src[n * 4] | (@as(u64, src[n * 4 + 1]) << 32));
            n += 1;
        }
        return n;
    }

    fn tag(sent: *Sent, word: u64) void {
        const loops: u32 = @intCast(word & 0x7fff);
        const flg: u2 = @truncate(word >> 58);
        const count: u32 = @intCast(word >> 60);
        const nreg = if (count == 0) 16 else count;
        sent.last = word & 0x8000 != 0;
        sent.left = switch (flg) {
            0 => loops * nreg,
            1 => (loops * nreg + 1) / 2,
            else => loops,
        };
    }

    pub fn quad(sent: *Sent, word: u64) void {
        if (sent.left > 0) sent.left -= 1 else sent.tag(word);
    }
};

pub const Gif = struct {
    path: [3]Path = @splat(.{}),
    ctrl: u32 = 0,
    mode: u32 = 0,
    vif_mask: bool = false,
    tag_low: u64 = 0,
    tag_high: u64 = 0,
    last_path: u32 = 0,
    fifo: Quad = .{},
    /// the quadwords that wait in PATH3
    wait: [16][2]u64 = @splat(.{ 0, 0 }),
    wait_at: u32 = 0,
    wait_count: u32 = 0,
    /// what the EE has sent on each path
    sent: [3]Sent = @splat(.{}),

    pub fn state(g: *Gif, s: *State) void {
        s.section("gif");
        s.count(6);
        s.ints(.{ &g.ctrl, &g.mode, &g.vif_mask, &g.tag_low, &g.tag_high, &g.last_path });
        for (&g.path) |*p| p.state(s);
        const n: u32 = @intCast(s.length(g.wait_count * 2, 32));
        for (0..n) |i| s.int(&g.wait[((g.wait_at * 2 + i) & 31) / 2][i & 1]);
        g.wait_count = n / 2;
        g.fifo.state(s);
    }

    pub fn pathReset(g: *Gif, i: usize) void {
        g.path[i].left = 0;
        g.path[i].last_eop = true;
        if (i == 2) g.wait_count = 0;
    }

    fn masked(g: *const Gif) bool {
        return g.mode & 1 != 0 or g.vif_mask or g.ctrl & 8 != 0;
    }

    /// Whether PATH3 is masked or stopped, which takes effect between packets.
    fn path3Holds(g: *const Gif) bool {
        return g.masked() and g.sent[2].left == 0 and g.sent[2].last;
    }

    pub fn path3CanPut(g: *const Gif) bool {
        return g.wait_count < 16;
    }

    /// Takes the places in the packets from the paths themselves.
    pub fn pathsFollow(g: *Gif) void {
        for (&g.sent, g.path) |*sent, p| {
            sent.left = if (p.flg == 1) (p.left + 1) / 2 else p.left;
            sent.last = p.last_eop;
        }
    }
};

/// Takes quadwords of a path that VIF1, VU1 or the GIF sent.
pub fn send(m: *Machine, i: usize, src: []const u32) void {
    m.delivery.work();
    const p = &m.gif.path[i];
    const quads: u32 = @intCast(src.len / 4);
    var n: u32 = 0;
    while (n < quads) {
        const rest = src[n * 4 ..];
        if (p.left > 0 and p.flg == 2) {
            n += image(m, i, rest);
        } else if (p.runs()) {
            const run = @min(p.left, quads - n);
            packedRun(m, i, rest[0 .. run * 4]);
            n += run;
        } else {
            put(m, i, rest[0..4].*);
            n += 1;
        }
    }
}

pub fn sendQuad(m: *Machine, i: usize, q: [2]u64) void {
    const words: [4]u32 = @bitCast(q);
    send(m, i, &words);
}

/// Takes a quadword on a path, without the FIFO of PATH3.
fn put(m: *Machine, i: usize, words: [4]u32) void {
    const q: [2]u64 = @bitCast(words);
    const p = &m.gif.path[i];
    if (p.left == 0) return tag(m, i, q[0], q[1]);
    switch (p.flg) {
        0 => packedData(m, i, q[0], q[1]),
        1 => {
            value(m, i, q[0]);
            if (p.left > 0) value(m, i, q[1]);
        },
        else => {
            m.gs.wordsIn(&words);
            p.left -= 1;
        },
    }
}

/// Takes the quadwords of image data at once. Returns how many.
fn image(m: *Machine, i: usize, src: []const u32) u32 {
    const p = &m.gif.path[i];
    const n = @min(@as(u32, @intCast(src.len / 4)), p.left);
    m.gs.wordsIn(src[0 .. n * 4]);
    p.left -= n;
    return n;
}

fn tag(m: *Machine, i: usize, word: u64, high: u64) void {
    const g = &m.gif;
    const p = &g.path[i];
    g.tag_low = word;
    g.tag_high = high;
    g.last_path = @intCast(i + 1);
    const loops: u32 = @intCast(word & 0x7fff);
    const eop = word & 0x8000 != 0;
    const pre = word & (1 << 46) != 0;
    const prim = (word >> 47) & 0x7ff;
    const flg: u32 = @intCast((word >> 58) & 3);
    const nreg: u32 = @intCast(word >> 60);
    p.loops = loops;
    p.last_eop = eop;
    m.gs.cur.q = 0x3f800000;
    if (loops == 0) return;
    if (flg <= 1 and pre) gspriv.writeGs(m, 0, prim);
    p.open(flg, if (nreg == 0) 16 else nreg, high);
}

/// Sends the PATH1 packet from quadword `quad` of a data memory on, until it ends or the memory has been wrapped once.
pub fn kick(m: *Machine, data: []const u32, quad: u32) void {
    const i = 0;
    const quads: u32 = @intCast(data.len / 4);
    const p = &m.gif.path[i];
    var q = quad;
    var n: u32 = 0;
    while (n < quads) {
        if (p.runs()) {
            const run = @min(p.left, quads - n, quads - q);
            packedRun(m, i, data[q * 4 ..][0 .. run * 4]);
            n += run;
            q = (q + run) & (quads - 1);
        } else {
            put(m, i, data[q * 4 ..][0..4].*);
            n += 1;
            q = (q + 1) & (quads - 1);
        }
        if (p.left == 0 and p.last_eop) break;
    }
}

fn packedRun(m: *Machine, i: usize, src: []const u32) void {
    const p = &m.gif.path[i];
    m.gs.packedRun(src, p.regs, p.nreg, p.index);
    p.advance(@intCast(src.len / 4));
}

fn packedData(m: *Machine, i: usize, word: u64, high: u64) void {
    const d = m.gif.path[i].next();
    // a register has x or red in its lowest bits
    const x = word & 0xffff;
    const y = (word >> 32) & 0xffff;
    const adc = high & (1 << 47) != 0;
    const fog = (high >> 36) & 0xff;
    const z = (high >> 4) & 0xffffff;
    const xy = x | (y << 16);
    switch (d) {
        0 => gspriv.writeGs(m, 0, word & 0x7ff),
        1 => {
            const c: [16]u8 = @bitCast([2]u64{ word, high });
            const rgba: u32 = @bitCast([4]u8{ c[0], c[4], c[8], c[12] });
            gspriv.writeGs(m, 1, rgba | (@as(u64, m.gs.cur.q) << 32));
        },
        2 => {
            gspriv.writeGs(m, 2, word);
            m.gs.cur.q = @truncate(high);
        },
        3 => gspriv.writeGs(m, 3, (word & 0x3fff) | (((word >> 32) & 0x3fff) << 16)),
        4, 12 => gspriv.writeGs(m, if (adc) 12 else d, xy | (z << 32) | (fog << 56)),
        5, 13 => gspriv.writeGs(m, if (adc) 13 else d, xy | (high << 32)),
        6...9 => gspriv.writeGs(m, d, word),
        10 => gspriv.writeGs(m, 10, fog << 56),
        14 => gspriv.writeGs(m, @intCast(high & 0xff), word),
        else => {},
    }
}

fn value(m: *Machine, i: usize, v: u64) void {
    const d = m.gif.path[i].next();
    if (d <= 0x0d and d != 0x0b) gspriv.writeGs(m, d, v);
}

// ---- PATH3 ----

pub fn path3Put(m: *Machine, q: [2]u64) void {
    const g = &m.gif;
    if (g.wait_count == 0 and !g.path3Holds()) {
        g.sent[2].quad(q[0]);
        sendQuad(m, 2, q);
        return;
    }
    if (g.wait_count < 16) {
        g.wait[(g.wait_at + g.wait_count) & 15] = q;
        g.wait_count += 1;
    }
}

/// Takes quadwords from memory. Returns how many; 0 when the next must go through `path3Put`.
pub fn path3Quads(m: *Machine, src: []const u32) u32 {
    const g = &m.gif;
    if (g.wait_count > 0 or g.path3Holds()) return 0;
    const n = g.sent[2].follow(src, g.masked());
    send(m, 2, src[0 .. n * 4]);
    return n;
}

/// Sends the queued data on once the mask is lifted, and lets the DMA continue.
pub fn path3Resume(m: *Machine) void {
    const g = &m.gif;
    while (g.wait_count > 0 and !g.path3Holds()) {
        const q = g.wait[g.wait_at];
        g.wait_at = (g.wait_at + 1) & 15;
        g.wait_count -= 1;
        g.sent[2].quad(q[0]);
        sendQuad(m, 2, q);
    }
    if (g.path3CanPut()) dmac.serviceChannel(m, dmac.gif);
}

// ---- registers ----

pub fn read(m: *Machine, a: u32) u32 {
    // the drawing has the paths
    if (a & 0xfff0 >= 0x3040) gspriv.sync(m);
    const g = &m.gif;
    const last = g.last_path;
    return switch (a & 0xfff0) {
        0x3010 => g.mode,
        0x3020 => blk: {
            // a packet of PATH1 has ended with its program
            const active: u32 = if (g.sent[1].left > 0) 2 else if (g.sent[2].left > 0) 3 else 0;
            break :blk (g.mode & 5) | (@as(u32, if (g.vif_mask) 2 else 0)) | (g.ctrl & 8) |
                (@as(u32, if (g.wait_count > 0) 0x40 else 0)) | (@as(u32, if (active != 0) 0x200 else 0)) |
                (active << 10) | (g.wait_count << 24);
        },
        0x3040 => low(u32, g.tag_low),
        0x3050 => low(u32, g.tag_low >> 32),
        0x3060 => low(u32, g.tag_high),
        0x3070 => low(u32, g.tag_high >> 32),
        0x3080 => if (last == 0) 0 else (g.path[last - 1].loopsLeft() & 0x7fff) | (g.path[last - 1].index << 16),
        0x3090 => g.path[2].loopsLeft() & 0x7fff,
        0x30a0 => if (last == 3) low(u32, g.tag_low) else 0,
        else => 0,
    };
}

pub fn write(m: *Machine, a: u32, size: u32, v: u64) void {
    const g = &m.gif;
    if (a >= 0x10006000) {
        if (g.fifo.write(a, size, v)) path3Put(m, g.fifo.q);
        return;
    }
    switch (a & 0xfff0) {
        0x3000 => {
            g.ctrl = low(u32, v) & 8;
            if (v & 1 != 0) {
                gspriv.sync(m);
                for (0..3) |i| g.pathReset(i);
                g.pathsFollow();
                g.vif_mask = false;
                g.mode = 0;
            }
            path3Resume(m);
        },
        0x3010 => {
            g.mode = low(u32, v) & 5;
            path3Resume(m);
        },
        else => {},
    }
}
