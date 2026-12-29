//! The registers of the IOP address space: interrupts, DMA, timers and the SIF. Other addresses retain what was written.

const std = @import("std");
const bits = @import("bits.zig");
const dev = @import("dev.zig");
const iop = @import("iop.zig");
const cdvd = @import("cdvd.zig");
const sio2 = @import("sio2.zig");
const spu2 = @import("spu2.zig");
const Machine = @import("machine.zig").Machine;
const State = @import("state.zig").State;
const Kept = @import("state.zig").Kept;

const low = bits.low;
const on = bits.on;

pub const irq_vblank_start = 0;
pub const irq_cdvd = 2;
const irq_dma = 3;
pub const irq_spu2 = 9;
pub const irq_vblank_end = 11;
pub const irq_sio2 = 17;

const start = 0x1000000;
const timer_irq = [6]u5{ 4, 5, 6, 14, 15, 16 };
const timer_div = [4]i64{ 1, 8, 16, 256 };

const spu_core0 = 4;
const spu_core1 = 7;
const channel_count = 14;

const Channel = struct {
    madr: u32 = 0,
    bcr: u32 = 0,
    chcr: u32 = 0,
    tadr: u32 = 0,

    /// the words of a transfer without a chain
    fn words(c: Channel) u32 {
        const size = c.bcr & 0xffff;
        const count = c.bcr >> 16;
        return if (c.chcr & 0x600 == 0x200 and count != 0) size *% count else size;
    }
};

const Timer = struct {
    count: i64 = 0,
    mode: u32 = 0,
    target: i64 = 0,
    fraction: i64 = 0,
};

pub const IopIo = struct {
    stat: u32 = 0,
    mask: u32 = 0,
    ctrl: u32 = 0,
    ch: [channel_count]Channel = @splat(.{}),
    /// the channels that are started, a bit for each
    started: u32 = 0,
    dpcr: u32 = 0x07777777,
    dicr: u32 = 0,
    dpcr2: u32 = 0,
    dicr2: u32 = 0,
    dmacen: u32 = 1,
    dmacinten: u32 = 1,
    t: [6]Timer = @splat(.{}),
    pending_clocks: i64 = 0,
    quiet_clocks: i64 = 0,
    kept: Kept = .{},
    /// the interrupt output may have changed
    dirty: bool = false,
    sif1_left: u32 = 0,
    sif1_address: u32 = 0,
    sif1_pad: u32 = 0,
    sif1_end: bool = false,
    sif1_irq: bool = false,
    /// bytes left in the transfer, or -1 when none started
    cdvd_left: i64 = -1,
    /// halfwords left in an AutoDMA transfer, or -1
    spu2_left: [2]i64 = .{ -1, -1 },
    ohci: [24]u32 = ohci_reset,

    pub fn asserted(x: *const IopIo) bool {
        return x.ctrl != 0 and x.stat & x.mask != 0;
    }

    fn enabled(x: *const IopIo, ch: u32) bool {
        const n: u5 = @intCast((ch % 7) * 4 + 3);
        return x.dmacen & 1 != 0 and on(if (ch < 7) x.dpcr else x.dpcr2, n);
    }

    /// DICR.31: the bus error flag, or the master enable with any channel flag. DMACINTEN bit 0 leaves only the bus error.
    fn master(x: *const IopIo) bool {
        if (on(x.dicr, 15)) return true;
        if (x.dmacinten & 1 == 0 or !on(x.dicr, 23)) return false;
        return (x.dicr >> 24) & 0x7f != 0 or (x.dicr2 >> 24) & 0x3f != 0;
    }

    /// Follows the start bit of CHCR.
    fn mark(x: *IopIo, ch: u32) void {
        const bit = @as(u32, 1) << @intCast(ch);
        x.started = if (x.ch[ch].chcr & start != 0) x.started | bit else x.started & ~bit;
    }

    /// whether timer `n` counts horizontal blanks instead of clocks
    fn countsLines(x: *const IopIo, n: usize) bool {
        return (n == 1 or n == 3) and on(x.t[n].mode, 8);
    }

    /// The ticks of timer `n` per IOP clock as a fraction. Timer 0 with bit 8 counts the 13.5 MHz pixel clock.
    fn rate(x: *const IopIo, n: usize) struct { num: i64, den: i64 } {
        const mode = x.t[n].mode;
        if (n == 0 and on(mode, 8)) return .{ .num = 1125, .den = 3072 };
        if (n == 2 and on(mode, 9)) return .{ .num = 1, .den = 8 };
        if (n >= 4) return .{ .num = 1, .den = timer_div[(mode >> 13) & 3] };
        return .{ .num = 1, .den = 1 };
    }

    /// the clocks before the first timer reaches its target or overflows
    fn timersQuiet(x: *const IopIo) i64 {
        var quiet: i64 = 1 << 40;
        for (x.t, 0..) |t, n| {
            if (x.countsLines(n)) continue;
            const r = x.rate(n);
            var ticks = wrapOf(n) - t.count;
            if (t.count < t.target and t.target - t.count < ticks) ticks = t.target - t.count;
            quiet = @min(quiet, @divTrunc(ticks * r.den - t.fraction + r.num - 1, r.num));
        }
        return quiet;
    }
};

/// The count at which timer `n` overflows.
fn wrapOf(n: usize) i64 {
    return if (n >= 3) 0x100000000 else 0x10000;
}

pub fn raise(m: *Machine, irq: u5) void {
    m.iio.stat |= @as(u32, 1) << irq;
    m.iio.dirty = true;
}

pub fn state(m: *Machine, s: *State) void {
    const x = &m.iio;
    s.section("iop io");
    s.count(17);
    s.ints(.{ &x.stat, &x.mask, &x.ctrl, &x.dpcr, &x.dicr, &x.dpcr2, &x.dicr2, &x.sif1_left, &x.sif1_address, &x.sif1_pad, &x.cdvd_left, &x.pending_clocks, &x.quiet_clocks, &x.spu2_left[0], &x.spu2_left[1], &x.dmacen, &x.dmacinten });
    s.flag(&x.sif1_end);
    s.flag(&x.sif1_irq);
    for (&x.ch, 0..) |*c, i| {
        s.count(4);
        s.ints(.{ &c.madr, &c.bcr, &c.chcr, &c.tadr });
        if (s.loading) x.mark(@intCast(i));
    }
    inline for (.{ "count", "mode", "target", "fraction" }) |name| {
        s.count(6);
        for (&x.t) |*t| s.int(&@field(t, name));
    }
    x.kept.state(s);
    m.cdvd.state(s);
    m.sio2.state(s);
    m.spu2.state(s);
    s.count(24);
    for (&x.ohci) |*v| s.int(v);
    if (s.loading) x.dirty = true;
}

// ---- registers ----

/// The channel of a DMA register.
fn channelOf(a: u32) ?u32 {
    if (a >= 0x1f801080 and a < 0x1f8010f0) return (a - 0x1f801080) >> 4;
    if (a >= 0x1f801500 and a < 0x1f801560) return 7 + ((a - 0x1f801500) >> 4);
    return null;
}

fn timerOf(a: u32) ?usize {
    return switch (a & ~@as(u32, 15)) {
        0x1f801100 => 0,
        0x1f801110 => 1,
        0x1f801120 => 2,
        0x1f801480 => 3,
        0x1f801490 => 4,
        0x1f8014a0 => 5,
        else => null,
    };
}

fn isWordRegister(a: u32) bool {
    return switch (a) {
        0x1f801070, 0x1f801074, 0x1f8010f0, 0x1f8010f4, 0x1f801570, 0x1f801574, 0x1f801578, 0x1f80157c => true,
        else => channelOf(a) != null,
    };
}

pub fn read(m: *Machine, a: u32, size: u32) u32 {
    if (a & 3 != 0 and size < 4 and isWordRegister(a & ~@as(u32, 3))) return get(m, a & ~@as(u32, 3), 4) >> @intCast((a & 3) * 8);
    return get(m, a, size);
}

fn get(m: *Machine, a: u32, size: u32) u32 {
    const x = &m.iio;
    switch (a) {
        0x1d000000...0x1d0000ff => return m.sif.iopRead(a & 0xff),
        0x1f402000...0x1f40203f => return cdvd.read(m, a),
        0x1f808200...0x1f8082ff => return sio2.read(m, a),
        0x1f900000...0x1f9007ff => return spu2.read(m, a, size),
        0x1f801600...0x1f80165f => return ohciRead(x, a),
        0x1f801070 => return x.stat,
        0x1f801074 => return x.mask,
        0x1f801078 => {
            // reading acknowledges the global enable
            const v = x.ctrl;
            x.ctrl = 0;
            x.dirty = true;
            return v;
        },
        0x1f8010f0 => return x.dpcr,
        0x1f8010f4 => return (x.dicr & 0x7fffffff) | @as(u32, if (x.master()) 0x80000000 else 0),
        0x1f801570 => return x.dpcr2,
        0x1f801574 => return x.dicr2,
        0x1f801578 => return x.dmacen,
        0x1f80157c => return x.dmacinten,
        else => {},
    }
    if (channelOf(a)) |ch| {
        const c = x.ch[ch];
        return switch (a & 15) {
            0 => c.madr,
            4 => c.bcr,
            8 => c.chcr,
            12 => c.tadr,
            else => 0,
        };
    }
    if (timerOf(a)) |t| return timerRead(x, t, a & 15);
    var v: u32 = 0;
    for (0..size) |i| v |= low(u32, x.kept.get(a + @as(u32, @intCast(i)))) << @intCast(i * 8);
    return v;
}

pub fn write(m: *Machine, a: u32, size: u32, v: u32) void {
    const word = a & ~@as(u32, 3);
    if (size < 4 and isWordRegister(word)) {
        const shift: u5 = @intCast((a & 3) * 8);
        const mask = @as(u32, if (size == 1) 0xff else 0xffff) << shift;
        // the bytes not written keep their value: ones for the acknowledge of I_STAT and zeros for the flags of DICR
        const old = switch (word) {
            0x1f801070 => 0xffffffff,
            0x1f8010f4 => m.iio.dicr & 0xffffff,
            0x1f801574 => m.iio.dicr2 & 0xffffff,
            else => get(m, word, 4),
        };
        return set(m, word, 4, (old & ~mask) | ((v << shift) & mask));
    }
    set(m, a, size, v);
}

fn set(m: *Machine, a: u32, size: u32, v: u32) void {
    switch (a) {
        0x1d000000...0x1d0000ff => dev.sifIopWrite(m, a & 0xff, v),
        0x1f402000...0x1f40203f => cdvd.write(m, a, v & 0xff),
        0x1f808200...0x1f8082ff => sio2.write(m, a, v),
        0x1f900000...0x1f9007ff => spu2.write(m, a, size, v),
        0x1f801600...0x1f80165f => ohciWrite(&m.iio, a, v),
        else => setOwn(m, a, size, v),
    }
}

/// The writes to the interrupt, DMA and timer registers.
fn setOwn(m: *Machine, a: u32, size: u32, v: u32) void {
    const x = &m.iio;
    const was = x.master();
    switch (a) {
        0x1f801070 => {
            x.stat &= v;
            x.dirty = true;
        },
        0x1f801074 => {
            x.mask = v;
            x.dirty = true;
        },
        0x1f801078 => {
            x.ctrl = v & 1;
            x.dirty = true;
        },
        0x1f8010f0 => {
            x.dpcr = v;
            service(m);
        },
        0x1f8010f4 => {
            writeDicr(x, &x.dicr, v, 0x7f);
            masterRose(m, was);
        },
        0x1f801570 => {
            x.dpcr2 = v;
            service(m);
        },
        0x1f801574 => {
            writeDicr(x, &x.dicr2, v, 0x3f);
            masterRose(m, was);
        },
        0x1f801578 => {
            x.dmacen = v & 1;
            service(m);
        },
        0x1f80157c => {
            x.dmacinten = v & 3;
            masterRose(m, was);
        },
        else => if (channelOf(a)) |ch| {
            setChannel(m, ch, a & 15, v);
        } else if (timerOf(a)) |t| {
            timerWrite(x, t, a & 15, v);
        } else {
            for (0..size) |i| x.kept.put(a + @as(u32, @intCast(i)), (v >> @intCast(8 * i)) & 0xff);
        },
    }
}

fn setChannel(m: *Machine, ch: u32, offset: u32, v: u32) void {
    const x = &m.iio;
    const c = &x.ch[ch];
    switch (offset) {
        0 => c.madr = v & 0xffffff,
        4 => c.bcr = v,
        8 => {
            c.chcr = v;
            x.mark(ch);
            if (v & start == 0) return;
            // a new CDVD transfer takes its size from the new BCR
            if (ch == 3) x.cdvd_left = -1;
            run(m, ch);
        },
        12 => c.tadr = v & 0xffffff,
        else => {},
    }
}

// ---- DMA ----

/// Writes DICR or DICR2: a 1 clears a flag of `flags`.
fn writeDicr(x: *IopIo, reg: *u32, v: u32, flags: u32) void {
    const left = (reg.* >> 24) & flags & ~((v >> 24) & flags);
    x.dirty = true;
    reg.* = (v & 0xffffff) | (left << 24);
}

/// Raises IRQ 3 when a register write set the master flag.
fn masterRose(m: *Machine, was: bool) void {
    if (!was and m.iio.master() and m.iio.dmacinten & 2 == 0) raise(m, irq_dma);
}

fn flag(m: *Machine, ch: u32) void {
    const x = &m.iio;
    if (ch < 7) x.dicr |= @as(u32, 1) << @intCast(24 + ch) else x.dicr2 |= @as(u32, 1) << @intCast(17 + ch);
    if (x.master() and x.dmacinten & 2 == 0) raise(m, irq_dma);
}

fn tagInterrupt(m: *Machine, ch: u5) void {
    if (on(m.iio.dicr2, ch)) flag(m, ch);
}

fn run(m: *Machine, ch: u32) void {
    const x = &m.iio;
    if (!x.enabled(ch)) return;
    const done = switch (ch) {
        3 => moveCdvd(m),
        spu_core0 => moveSpu2(m, 0, ch),
        spu_core1 => moveSpu2(m, 1, ch),
        9 => moveSif0(m),
        10 => moveSif1(m),
        11 => moveSio2In(m),
        12 => moveSio2Out(m),
        else => true,
    };
    if (!done) return;
    x.ch[ch].chcr &= ~@as(u32, start);
    x.mark(ch);
    const wanted = if (ch < 7) on(x.dicr, @intCast(16 + ch)) else on(x.dicr2, @intCast(9 + ch));
    if (wanted) flag(m, ch);
}

/// The channel that takes the replies of the SIO2 runs when they come.
pub fn sio2Received(m: *Machine) void {
    if (m.iio.ch[12].chcr & start != 0) run(m, 12);
}

/// Whether a channel can advance now, leaving out those that wait for an empty FIFO or a full AutoDMA buffer.
pub fn runnable(m: *const Machine) bool {
    const x = &m.iio;
    var left = x.started;
    while (left != 0) : (left &= left - 1) {
        const ch: u32 = @ctz(left);
        if (!x.enabled(ch)) continue;
        const waits = switch (ch) {
            10 => m.sif.f1.count == 0,
            3 => x.cdvd_left > 0 and m.cdvd.data_pos >= m.cdvd.data_len,
            12 => !m.sio2.reply_ready,
            spu_core0 => x.spu2_left[0] >= 512 and m.spu2.core[0].adma_free <= 0,
            spu_core1 => x.spu2_left[1] >= 512 and m.spu2.core[1].adma_free <= 0,
            else => false,
        };
        if (!waits) return true;
    }
    return false;
}

/// Retries the channels that are waiting, in order.
pub fn service(m: *Machine) void {
    var left = m.iio.started;
    while (left != 0) : (left &= left - 1) run(m, @ctz(left));
}

/// SIF1: EE to IOP. A packet starts with the IOP tag, address | flags and a word count, and its data is padded to quadwords.
fn moveSif1(m: *Machine) bool {
    const x = &m.iio;
    const c = &x.ch[10];
    const f = &m.sif.f1;
    if (c.chcr & 0x40000400 == 0) {
        var left = c.words();
        while (left > 0 and f.count > 0) : (left -= 1) {
            iop.write(m, u32, c.madr, f.pop());
            c.madr +%= 4;
        }
        c.bcr = (c.bcr & ~@as(u32, 0xffff)) | (left & 0xffff);
        return left == 0;
    }
    while (true) {
        if (x.sif1_left == 0 and !x.sif1_end) {
            if (f.count < 4) return false;
            const w0 = f.pop();
            const w1 = f.pop();
            _ = f.pop();
            _ = f.pop();
            x.sif1_address = w0 & 0xffffff;
            x.sif1_end = on(w0, 31);
            x.sif1_irq = on(w0, 30);
            x.sif1_left = w1;
            x.sif1_pad = (4 -% (w1 & 3)) & 3;
        }
        while (x.sif1_left > 0) {
            if (f.count < @as(u64, x.sif1_left) + x.sif1_pad) return false;
            iop.write(m, u32, x.sif1_address, f.pop());
            x.sif1_address +%= 4;
            x.sif1_left -= 1;
            if (x.sif1_left == 0) {
                for (0..x.sif1_pad) |_| _ = f.pop();
            }
        }
        if (x.sif1_irq) {
            x.sif1_irq = false;
            tagInterrupt(m, 10);
        }
        if (x.sif1_end) {
            x.sif1_end = false;
            return true;
        }
    }
}

/// Puts `count` words into the FIFO to the EE, padded to quadwords.
fn pushSif0(m: *Machine, address: u32, count: u32) void {
    for (0..count) |i| m.sif.f0.push(iop.read(m, u32, address +% @as(u32, @truncate(i)) *% 4));
    for (0..(4 -% (count & 3)) & 3) |_| m.sif.f0.push(0);
}

/// SIF0: IOP to EE. The tags of a chain are four words at TADR: address | flags, a word count, and the EE tag.
fn moveSif0(m: *Machine) bool {
    const c = &m.iio.ch[9];
    if (c.chcr & 0x40000400 == 0) {
        pushSif0(m, c.madr, c.words());
        return true;
    }
    for (0..0x10000) |_| {
        const at = c.tadr;
        var tag: [4]u32 = undefined;
        for (&tag, 0..) |*w, i| w.* = iop.read(m, u32, at +% @as(u32, @intCast(i)) * 4);
        for ([_]u32{ tag[2], tag[3], 0, 0 }) |w| m.sif.f0.push(w);
        pushSif0(m, tag[0] & 0xffffff, tag[1]);
        c.tadr +%= 16;
        if (on(tag[0], 30)) tagInterrupt(m, 9);
        if (on(tag[0], 31)) break;
    }
    return true;
}

/// Channel 3 moves the sectors read by the drive to memory.
fn moveCdvd(m: *Machine) bool {
    const x = &m.iio;
    const c = &x.ch[3];
    const d = &m.cdvd;
    if (x.cdvd_left < 0) x.cdvd_left = @as(i64, c.words() *% 4);
    while (x.cdvd_left > 0 and d.data_pos < d.data_len) {
        iop.write(m, u8, c.madr, d.data[d.data_pos]);
        d.data_pos += 1;
        c.madr +%= 1;
        x.cdvd_left -= 1;
    }
    if (x.cdvd_left > 0) return false;
    x.cdvd_left = -1;
    return true;
}

/// Channel 11 sends the command bytes, a command in each block.
fn moveSio2In(m: *Machine) bool {
    const c = m.iio.ch[11];
    const size = (c.bcr & 0xffff) * 4;
    const count = @max(c.bcr >> 16, 1);
    for (0..count) |b| {
        for (0..size) |i| m.sio2.blockByte(iop.read(m, u8, c.madr +% @as(u32, @truncate(b * size + i))));
        m.sio2.blockEnd(size);
    }
    return true;
}

/// Channel 12 receives the replies, each at the start of a block.
fn moveSio2Out(m: *Machine) bool {
    const x = &m.sio2;
    if (!x.reply_ready) return false;
    const c = m.iio.ch[12];
    const size = (c.bcr & 0xffff) * 4;
    const count = c.bcr >> 16;
    if (count > 1 and x.replies == count) {
        for (0..count) |b| {
            const reply = x.reply[b * 512 ..][0..@min(x.reply_len[b], size)];
            for (reply, 0..) |v, i| iop.write(m, u8, c.madr +% @as(u32, @truncate(b * size + i)), v);
        }
        x.replies = 0;
        x.in_count = 0;
        x.reply_ready = false;
        return true;
    }
    x.reply_ready = false;
    for (0..c.words() *% 4) |i| {
        const v = x.receive();
        iop.write(m, u8, c.madr +% @as(u32, @truncate(i)), @truncate(v));
    }
    return true;
}

/// Channel 4 serves core 0 of the SPU2 and channel 7 core 1. With AutoDMA the blocks of 512 halfwords go to the input buffer as fast as the core plays them.
fn moveSpu2(m: *Machine, core: u32, ch: u32) bool {
    const x = &m.iio;
    const c = &x.ch[ch];
    const playing = &m.spu2.core[core];
    if (c.chcr & 1 == 0) {
        for (0..c.words() *% 2) |_| {
            iop.write(m, u16, c.madr, @truncate(spu2.readTransfer(m, core)));
            c.madr +%= 2;
        }
        return true;
    }
    if (!playing.adma_active) {
        for (0..c.words() *% 2) |_| {
            spu2.writeTransfer(m, core, iop.read(m, u16, c.madr));
            c.madr +%= 2;
        }
        return true;
    }
    const left = &x.spu2_left[core];
    if (left.* < 0) left.* = @as(i64, c.words() *% 2);
    while (left.* >= 512 and playing.adma_free > 0) {
        spu2.admaBlock(m, core, c.madr);
        c.madr +%= 1024;
        left.* -= 512;
    }
    if (left.* >= 512) return false;
    left.* = -1;
    return true;
}

// ---- timers ----

fn timerRead(x: *IopIo, n: usize, offset: u32) u32 {
    timersFlush(x);
    const t = &x.t[n];
    switch (offset) {
        0 => return low(u32, t.count),
        4 => {
            // reading clears the reached flags
            const v = t.mode;
            t.mode = v & ~@as(u32, 0x1800);
            return v;
        },
        8 => return low(u32, t.target),
        else => return 0,
    }
}

fn timerWrite(x: *IopIo, n: usize, offset: u32, v: u32) void {
    timersFlush(x);
    const t = &x.t[n];
    const wide: u32 = if (n >= 3) 0xffffffff else 0xffff;
    switch (offset) {
        0 => t.count = v & wide,
        4 => {
            // a write enables the interrupt (bit 10) and resets the count
            t.mode = (v & @as(u32, if (n >= 4) 0x63ff else 0x3ff)) | 0x400;
            t.count = 0;
            t.fraction = 0;
        },
        8 => {
            t.target = v & wide;
            if (!on(t.mode, 7)) t.mode |= 0x400;
        },
        else => {},
    }
    x.quiet_clocks = x.timersQuiet();
}

/// the IOP clocks before the next event of a timer or the SPU2
pub fn nextEvent(m: *const Machine) i64 {
    const x = &m.iio;
    const timer = if (x.quiet_clocks > x.pending_clocks) x.quiet_clocks - x.pending_clocks else 1;
    return @min(timer, m.spu2.nextEvent());
}

/// Advances the devices and the timers by `clocks` IOP clocks. The timers take them when one could reach its target or overflow, or at an access.
pub fn advance(m: *Machine, clocks: i64) void {
    cdvd.advance(m, clocks);
    spu2.advance(m, clocks);
    m.iio.pending_clocks += clocks;
    if (m.iio.pending_clocks >= m.iio.quiet_clocks) timersFlush(&m.iio);
}

fn timersFlush(x: *IopIo) void {
    const clocks = x.pending_clocks;
    x.pending_clocks = 0;
    if (clocks != 0) {
        for (&x.t, 0..) |*t, n| {
            if (x.countsLines(n)) continue;
            const r = x.rate(n);
            const sum = t.fraction + clocks * r.num;
            const ticks = @divTrunc(sum, r.den);
            t.fraction = sum - ticks * r.den;
            if (ticks != 0) tick(x, n, ticks);
        }
    }
    x.quiet_clocks = x.timersQuiet();
}

pub fn hblank(m: *Machine) void {
    const x = &m.iio;
    if (x.countsLines(1)) tick(x, 1, 1);
    if (x.countsLines(3)) tick(x, 3, 1);
}

fn tick(x: *IopIo, n: usize, ticks: i64) void {
    const t = &x.t[n];
    const mode = t.mode;
    const limit = wrapOf(n);
    const before = t.count;
    var count = before + ticks;
    if (before < t.target and count >= t.target) {
        timerEvent(x, n, 0x800, on(mode, 4));
        if (on(mode, 3)) count -= t.target;
    }
    if (count >= limit) {
        count = @rem(count, limit);
        timerEvent(x, n, 0x1000, on(mode, 5));
    }
    t.count = count;
}

/// Sets the reached flag and interrupts when mode bit 10 allows it. Without repeat the interrupt clears bit 10; with repeat and LEVL every event toggles it.
fn timerEvent(x: *IopIo, n: usize, reached: u32, enabled: bool) void {
    const t = &x.t[n];
    t.mode |= reached;
    const mode = t.mode;
    if (!enabled) return;
    const open = on(mode, 10);
    if (mode & 0xc0 == 0xc0) {
        t.mode ^= 0x400;
    } else if (open and !on(mode, 6)) {
        t.mode &= ~@as(u32, 0x400);
    }
    if (open) {
        x.stat |= @as(u32, 1) << timer_irq[n];
        x.dirty = true;
    }
}

// ---- the USB host controller, with nothing connected ----

const ohci_reset: [24]u32 = blk: {
    var r: [24]u32 = @splat(0);
    r[0] = 0x10;
    r[0x34 >> 2] = 0x2edf;
    r[0x44 >> 2] = 0x628;
    r[0x48 >> 2] = 2;
    break :blk r;
};

fn ohciRead(x: *const IopIo, a: u32) u32 {
    const o = (a - 0x1f801600) & ~@as(u32, 3);
    return switch (o) {
        0x14 => x.ohci[4],
        0x38, 0x3c, 0x50, 0x54, 0x58 => 0,
        else => x.ohci[o >> 2],
    };
}

fn ohciWrite(x: *IopIo, a: u32, v: u32) void {
    const o = (a - 0x1f801600) & ~@as(u32, 3);
    switch (o) {
        0x00, 0x38, 0x3c, 0x48, 0x50, 0x54, 0x58 => {},
        0x08 => {
            if (v & 1 != 0) x.ohci = ohci_reset;
            x.ohci[2] |= v & ~@as(u32, 1);
        },
        0x0c => x.ohci[3] &= ~v,
        0x10 => x.ohci[4] |= v,
        0x14 => x.ohci[4] &= ~v,
        else => x.ohci[o >> 2] = v,
    }
}
