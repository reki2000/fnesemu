//! The DMA controller of the EE. What it models and what is not verified is described in dmac.dart.

const std = @import("std");
const bits = @import("bits.zig");
const bus = @import("bus.zig");
const dev = @import("dev.zig");
const gif_ = @import("gif.zig");
const vif = @import("vif.zig");
const gspriv = @import("gspriv.zig");
const Machine = @import("machine.zig").Machine;
const State = @import("state.zig").State;

const low = bits.low;
const on = bits.on;

pub const vif0 = 0;
pub const vif1 = 1;
pub const gif = 2;
const from_ipu = 3;
const to_ipu = 4;
const sif0 = 5;
const sif1 = 6;
const from_spr = 8;
const to_spr = 9;

const str = 0x100;
const tie = 0x80;
const tte = 0x40;

const d_stall = 0x2000;
const d_mfifo_empty = 0x4000;

const Channel = struct {
    chcr: u32 = 0,
    madr: u32 = 0,
    qwc: u32 = 0,
    tadr: u32 = 0,
    asr0: u32 = 0,
    asr1: u32 = 0,
    sadr: u32 = 0,
    /// a chain in the middle of a packet moves the rest before the next tag
    in_packet: bool = false,
    packet_ends: bool = false,

    fn mode(c: *const Channel) u32 {
        return (c.chcr >> 2) & 3;
    }
};

fn channel(a: u32) ?usize {
    return switch (a & 0xfc00) {
        0x8000 => 0,
        0x9000 => 1,
        0xa000 => 2,
        0xb000 => 3,
        0xb400 => 4,
        0xc000 => 5,
        0xc400 => 6,
        0xc800 => 7,
        0xd000 => 8,
        0xd400 => 9,
        else => null,
    };
}

pub const Dmac = struct {
    ch: [10]Channel = @splat(.{}),
    ctrl: u32 = 0,
    stat: u32 = 0,
    pcr: u32 = 0,
    sqwc: u32 = 0,
    rbsr: u32 = 0,
    rbor: u32 = 0,
    stadr: u32 = 0,
    enabler: u32 = 0,
    /// the quadwords of the GIF transfer that runs now
    moved: i64 = 0,
    /// the bus clocks until the GIF channel finishes
    gif_left: i64 = 0,
    gif_finishing: bool = false,
    sif0_end: bool = false,
    sif0_irq: bool = false,
    dirty: bool = false,
    quad: [2]u64 = .{ 0, 0 },

    pub fn state(d: *Dmac, s: *State) void {
        s.section("dmac");
        for (&d.ch) |*c| {
            s.count(7);
            s.ints(.{ &c.chcr, &c.madr, &c.qwc, &c.tadr, &c.asr0, &c.asr1, &c.sadr });
            s.flag(&c.in_packet);
            s.flag(&c.packet_ends);
        }
        s.count(10);
        s.ints(.{ &d.ctrl, &d.stat, &d.pcr, &d.sqwc, &d.rbsr, &d.rbor, &d.stadr, &d.enabler, &d.moved, &d.gif_left });
        s.array(&d.quad);
        s.flag(&d.sif0_end);
        s.flag(&d.sif0_irq);
        s.flag(&d.gif_finishing);
        d.dirty = true;
    }

    /// The COP0 condition: every channel selected in D_PCR has its D_STAT bit.
    pub fn condition(d: *const Dmac) bool {
        return (~d.pcr | d.stat) & 0x3ff == 0x3ff;
    }

    pub fn asserted(d: *const Dmac) bool {
        return d.stat & (d.stat >> 16) & (0x3ff | d_stall | d_mfifo_empty) != 0;
    }

    inline fn active(d: *const Dmac, i: usize) bool {
        return d.ch[i].chcr & str != 0 and d.ctrl & 1 != 0;
    }

    fn stallSource(d: *const Dmac) ?usize {
        return switch ((d.ctrl >> 4) & 3) {
            1 => sif0,
            2 => from_spr,
            3 => from_ipu,
            else => null,
        };
    }

    fn stallDrain(d: *const Dmac) ?usize {
        return switch ((d.ctrl >> 6) & 3) {
            1 => vif1,
            2 => gif,
            3 => sif1,
            else => null,
        };
    }

    /// The drain channel of the MFIFO.
    fn drain(d: *const Dmac) ?usize {
        return switch ((d.ctrl >> 2) & 3) {
            2 => vif1,
            3 => gif,
            else => null,
        };
    }

    /// Whether a channel is in a REFS packet that may not read at D_STADR yet.
    fn stalled(d: *const Dmac, i: usize) bool {
        const c = &d.ch[i];
        return d.stallDrain() == i and c.mode() == 1 and (c.chcr >> 28) & 7 == 4 and c.madr >= d.stadr;
    }

    fn ring(d: *const Dmac, a: u32) u32 {
        return d.rbor | (a & d.rbsr);
    }

    fn inRing(d: *const Dmac, i: usize) bool {
        return if (i == from_spr) d.drain() != null else d.drain() == i;
    }

    pub fn read(d: *const Dmac, a: u32) u32 {
        if (a == 0x1000f520) return d.enabler;
        if (a >= 0x1000e000) return switch (a & 0xff) {
            0x00 => d.ctrl,
            0x10 => d.stat,
            0x20 => d.pcr,
            0x30 => d.sqwc,
            0x40 => d.rbsr,
            0x50 => d.rbor,
            0x60 => d.stadr,
            else => 0,
        };
        const c = &d.ch[channel(a) orelse return 0];
        return switch (a & 0xf0) {
            0x00 => c.chcr,
            0x10 => c.madr,
            0x20 => c.qwc,
            0x30 => c.tadr,
            0x40 => c.asr0,
            0x50 => c.asr1,
            0x80 => c.sadr,
            else => 0,
        };
    }
};

fn setStadr(m: *Machine, a: u32) void {
    m.dma.stadr = a;
    if (m.dma.stallDrain()) |d| {
        if (m.dma.active(d)) run(m, d);
    }
}

pub fn write(m: *Machine, a: u32, v: u32) void {
    const d = &m.dma;
    if (a == 0x1000f590) {
        d.enabler = v;
        return;
    }
    if (a >= 0x1000e000) {
        switch (a & 0xff) {
            0x00 => d.ctrl = v,
            0x10 => {
                // the low half clears and the high half toggles
                d.stat = (d.stat & 0xffff & ~v) | ((d.stat ^ v) & 0xffff0000);
                d.dirty = true;
            },
            0x20 => d.pcr = v,
            0x30 => d.sqwc = v,
            0x40 => d.rbsr = v,
            0x50 => d.rbor = v,
            0x60 => setStadr(m, v),
            else => {},
        }
        return;
    }
    const i = channel(a) orelse return;
    const c = &d.ch[i];
    switch (a & 0xf0) {
        0x00 => {
            // while a channel runs, only STR can be written
            if (c.chcr & str != 0) {
                if (v & str == 0) c.chcr &= ~@as(u32, str);
                return;
            }
            c.chcr = v;
            if (i == sif0) {
                d.sif0_end = false;
                d.sif0_irq = false;
            }
            if (v & str != 0) restart(c);
            if (d.active(i)) run(m, i);
        },
        0x10 => c.madr = v,
        0x20 => c.qwc = v & 0xffff,
        0x30 => c.tadr = v,
        0x40 => c.asr0 = v,
        0x50 => c.asr1 = v,
        0x80 => c.sadr = v,
        else => {},
    }
}

/// A source chain that starts with a nonzero QWC takes the TAG field of CHCR as the last tag read.
fn restart(c: *Channel) void {
    if (c.mode() != 1 or c.qwc == 0) {
        c.in_packet = false;
        return;
    }
    const id = (c.chcr >> 28) & 7;
    c.in_packet = true;
    c.packet_ends = id == 0 or id == 7 or (on(c.chcr, 31) and c.chcr & tie != 0);
}

/// The physical address of a DMA address, whose bit 31 selects the scratchpad.
inline fn place(a: u32) u32 {
    return if (on(a, 31)) bus.scratch_base + (a & 0x3ff0) else a & 0x7ffffff0;
}

fn load(m: *Machine, a: u32) void {
    const p = place(a);
    m.dma.quad = .{ dev.physRead64(m, p), dev.physRead64(m, p + 8) };
}

fn store(m: *Machine, a: u32) void {
    const p = place(a);
    dev.physWrite64(m, p, m.dma.quad[0]);
    dev.physWrite64(m, p + 8, m.dma.quad[1]);
}

/// Resumes the channels that wait for the IOP and the IPU.
pub fn service(m: *Machine) void {
    if (m.dma.active(sif0)) run(m, sif0);
    serviceIpu(m);
}

pub fn serviceIpu(m: *Machine) void {
    if (m.dma.active(to_ipu)) run(m, to_ipu);
    if (m.dma.active(from_ipu)) run(m, from_ipu);
}

/// Whether `service` would move data.
pub fn needsService(m: *const Machine) bool {
    const d = &m.dma;
    return (d.active(sif0) and m.sif.f0.count >= 4) or (d.active(to_ipu) and m.ipu.canPut()) or
        (d.active(from_ipu) and m.ipu.out_count > 0);
}

pub fn advance(m: *Machine, clocks: i64) void {
    const d = &m.dma;
    if (!d.gif_finishing) return;
    d.gif_left -= clocks;
    if (d.gif_left > 0) return;
    d.gif_finishing = false;
    finish(m, gif);
    vif.resumeFlush(m, 1);
    serviceChannel(m, vif1);
}

pub fn serviceChannel(m: *Machine, i: usize) void {
    // the GIF chain has ended when only its completion is pending
    if (i == gif and m.dma.gif_finishing) return;
    if (m.dma.active(i)) run(m, i);
}

fn run(m: *Machine, i: usize) void {
    const d = &m.dma;
    const c = &d.ch[i];
    if (i == gif) d.moved = 0;
    if (i == from_spr and d.drain() != null) c.madr = d.ring(c.madr);
    switch (c.mode()) {
        0 => if (!normal(m, i)) return,
        1 => {
            if (!(if (i == sif0) destChain(m, i) else chain(m, i))) return;
        },
        2 => interleave(m, i),
        else => {},
    }
    if (i == from_spr) {
        if (d.drain()) |to| {
            finish(m, i);
            if (d.ch[to].chcr & str != 0) run(m, to);
            return;
        }
    }
    if (i == gif and d.moved > 0) {
        d.gif_left = d.moved;
        d.gif_finishing = true;
        return;
    }
    finish(m, i);
}

fn finish(m: *Machine, i: usize) void {
    m.dma.ch[i].chcr &= ~@as(u32, str);
    m.dma.stat |= @as(u32, 1) << @intCast(i);
    m.dma.dirty = true;
}

/// Whether the channel reads memory; VIF1 can also read from the GS.
fn fromMemory(m: *const Machine, i: usize) bool {
    if (i == vif1) return m.dma.ch[i].chcr & 1 != 0;
    return i == vif0 or i == gif or i == to_ipu or i == sif1;
}

// ---- the devices at the other end ----

fn put(m: *Machine, i: usize) void {
    const q = m.dma.quad;
    switch (i) {
        vif0, vif1 => vif.put(m, i, q),
        gif => gif_.path3Put(m, q),
        to_ipu => m.ipu.put(q),
        sif1 => {
            const words: [4]u32 = @bitCast(q);
            for (words) |w| m.sif.f1.push(w);
        },
        else => {},
    }
}

fn get(m: *Machine, i: usize) void {
    const q = &m.dma.quad;
    q.* = .{ 0, 0 };
    switch (i) {
        vif1 => if (m.vif[1].fdr) {
            gspriv.sync(m);
            var words: [4]u32 = undefined;
            for (&words) |*w| w.* = m.gs.readWord();
            q.* = @bitCast(words);
        },
        from_ipu => if (m.ipu.out_count >= 2) {
            q[0] = m.ipu.pop();
            q[1] = m.ipu.pop();
        },
        sif0 => if (m.sif.f0.count >= 4) {
            var words: [4]u32 = undefined;
            for (&words) |*w| w.* = m.sif.f0.pop();
            q.* = @bitCast(words);
        },
        else => {},
    }
}

/// Whether the device can take or give a quadword now.
inline fn ready(m: *const Machine, i: usize) bool {
    return switch (i) {
        vif0, vif1 => m.vif[i].canPut(),
        gif => m.gif.path3CanPut(),
        from_ipu => m.ipu.out_count > 0,
        to_ipu => m.ipu.canPut(),
        sif0 => m.sif.f0.count >= 4,
        else => true,
    };
}

/// Moves one quadword in the direction of the channel.
fn move(m: *Machine, i: usize, a: u32) void {
    const c = &m.dma.ch[i];
    if (i == to_spr) {
        load(m, a);
        store(m, 0x80000000 | c.sadr);
        c.sadr = (c.sadr + 16) & 0x3ff0;
    } else if (i == from_spr) {
        load(m, 0x80000000 | c.sadr);
        store(m, a);
        c.sadr = (c.sadr + 16) & 0x3ff0;
    } else if (fromMemory(m, i)) {
        load(m, a);
        put(m, i);
    } else {
        get(m, i);
        store(m, a);
    }
}

// ---- the transfers; false when they wait for a device ----

fn normal(m: *Machine, i: usize) bool {
    const source = m.dma.stallSource() == i;
    const start = m.dma.ch[i].madr;
    const done = moveAll(m, i);
    if (source and m.dma.ch[i].madr != start) setStadr(m, m.dma.ch[i].madr);
    return done;
}

/// Gives quadwords of the main memory to the VIF or the GIF at once. Returns how many; 0 when the next must go through `move`.
fn bulk(m: *Machine, i: usize) u32 {
    const c = &m.dma.ch[i];
    if (!fromMemory(m, i) or on(c.madr, 31) or m.dma.inRing(i) or m.dma.stallDrain() == i) return 0;
    const a = c.madr & 0x7ffffff0;
    if (a >= bus.ee_ram or a + c.qwc * 16 > bus.ee_ram) return 0;
    const ram: *const [bus.ee_ram / 4]u32 = @ptrCast(m.bus.ram);
    const src = ram[a / 4 ..][0 .. c.qwc * 4];
    return if (i == gif) gif_.path3Quads(m, src) else vif.quads(m, i, src);
}

fn moveAll(m: *Machine, i: usize) bool {
    const d = &m.dma;
    const c = &d.ch[i];
    while (c.qwc > 0) {
        if (!ready(m, i)) return false;
        if (d.stalled(i)) {
            d.stat |= d_stall;
            d.dirty = true;
            return false;
        }
        if (i < 2 or (i == gif and c.qwc > 1)) {
            const k = bulk(m, i);
            if (k > 0) {
                if (i == gif) d.moved += k;
                c.madr += k * 16;
                c.qwc -= k;
                continue;
            }
        }
        move(m, i, c.madr);
        if (i == gif) d.moved += 1;
        c.madr +%= 16;
        // the end of the ring; a REF packet elsewhere does not reach it
        if (c.madr == d.rbor +% d.rbsr +% 16 and d.inRing(i)) c.madr = d.rbor;
        c.qwc -= 1;
    }
    return true;
}

/// SIF0: every packet starts with a tag from the source.
fn destChain(m: *Machine, i: usize) bool {
    const d = &m.dma;
    const c = &d.ch[i];
    while (true) {
        if (c.qwc == 0 and !d.sif0_end) {
            if (!ready(m, i)) return false;
            get(m, i);
            const tag = d.quad[0];
            const t = low(u32, tag);
            c.chcr = (c.chcr & 0xffff) | (t & 0xffff0000);
            c.qwc = t & 0xffff;
            c.madr = low(u32, tag >> 32) & 0x7ffffff0;
            d.sif0_end = (t >> 28) & 7 == 7;
            d.sif0_irq = on(t, 31);
        }
        if (!normal(m, i)) return false;
        const done = d.sif0_end or (d.sif0_irq and c.chcr & tie != 0);
        d.sif0_irq = false;
        if (done) {
            d.sif0_end = false;
            return true;
        }
    }
}

fn interleave(m: *Machine, i: usize) void {
    const c = &m.dma.ch[i];
    const skip = m.dma.sqwc & 0xff;
    const size = (m.dma.sqwc >> 16) & 0xff;
    if (size == 0) return;
    while (c.qwc > 0) {
        const n = @min(c.qwc, size);
        for (0..n) |_| {
            move(m, i, c.madr);
            c.madr +%= 16;
        }
        c.qwc -= n;
        c.madr +%= skip * 16;
    }
}

fn chain(m: *Machine, i: usize) bool {
    if (!fromMemory(m, i) and i != from_spr and i != to_spr) return true;
    const d = &m.dma;
    const c = &d.ch[i];
    for (0..0x100000) |_| {
        if (c.in_packet) {
            if (!normal(m, i)) return false;
            c.in_packet = false;
            if (c.packet_ends) return true;
            continue;
        }
        if (d.drain() == i) {
            c.tadr = d.ring(c.tadr);
            if (c.tadr == d.ch[from_spr].madr) {
                d.stat |= d_mfifo_empty;
                d.dirty = true;
                return false;
            }
        }
        const at = c.tadr;
        load(m, at);
        const tag = d.quad[0];
        if (c.chcr & tte != 0) {
            if (i == to_spr) {
                // the scratchpad takes the whole tag quadword
                store(m, 0x80000000 | c.sadr);
                c.sadr = (c.sadr + 16) & 0x3ff0;
            } else if (i < 2) {
                vif.putTag(m, i, d.quad[1]);
            } else if (i != gif and i != from_spr) {
                put(m, i);
            }
        }
        const t = low(u32, tag);
        const qwc = t & 0xffff;
        const id = (t >> 28) & 7;
        const target = low(u32, tag >> 32);
        var chcr = (c.chcr & 0xffff) | (t & 0xffff0000);
        c.chcr = chcr;
        c.qwc = qwc;
        var madr = at +% 16;
        var next = at +% 16;
        var end = false;
        const asp = (chcr >> 4) & 3;
        switch (id) {
            0 => {
                madr = target;
                end = true;
            },
            1 => next = madr +% qwc * 16,
            2 => next = target,
            3, 4 => madr = target,
            5 => {
                c.madr = madr;
                if (asp >= 2) return true;
                if (asp == 0) c.asr0 = madr +% qwc * 16 else c.asr1 = madr +% qwc * 16;
                chcr = (chcr & ~@as(u32, 0x30)) | ((asp + 1) << 4);
                next = target;
            },
            6 => {
                if (asp == 0) {
                    end = true;
                } else {
                    next = if (asp == 1) c.asr0 else c.asr1;
                    chcr = (chcr & ~@as(u32, 0x30)) | ((asp - 1) << 4);
                }
            },
            else => end = true,
        }
        // the data after the tag is in the ring too
        if (d.drain() == i and id != 0 and id != 3 and id != 4) madr = d.ring(madr);
        c.chcr = chcr;
        c.madr = madr;
        c.tadr = next;
        const stops = end or (on(t, 31) and chcr & tie != 0);
        if (!normal(m, i)) {
            c.in_packet = true;
            c.packet_ends = stops;
            return false;
        }
        if (stops) return true;
    }
    return true;
}
