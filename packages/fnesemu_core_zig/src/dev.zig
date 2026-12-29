//! The interrupt controller, the timers, the link to the IOP and the register map of the EE.

const std = @import("std");
const bits = @import("bits.zig");
const bus = @import("bus.zig");
const gif = @import("gif.zig");
const vif = @import("vif.zig");
const dmac = @import("dmac.zig");
const gspriv = @import("gspriv.zig");
const ipu = @import("ipu.zig");
const cdvd = @import("cdvd.zig");
const Machine = @import("machine.zig").Machine;
const State = @import("state.zig").State;
const Kept = @import("state.zig").Kept;
const Quad = @import("quad.zig").Quad;

const low = bits.low;
const on = bits.on;

pub const int_gs = 0;
const int_sbus = 1;
pub const int_vblank_start = 2;
pub const int_vblank_end = 3;
pub const int_vif0 = 4;
pub const int_ipu = 8;
const int_timer0 = 9;

const tm_enable = 0x80;
const tm_compare = 0x400;
const tm_overflow = 0x800;

pub const Intc = struct {
    stat: u32 = 0,
    mask: u32 = 0,
    /// a register changed the output since it was last read
    dirty: bool = false,

    pub fn raise(c: *Intc, line: u5) void {
        c.stat |= @as(u32, 1) << line;
        c.dirty = true;
    }

    fn write(c: *Intc, a: u32, v: u32) void {
        if (a == 0x1000f000) c.stat &= ~v else c.mask = (c.mask ^ v) & 0x7fff;
        c.dirty = true;
    }
};

const Timer = struct {
    count: u32 = 0,
    mode: u32 = 0,
    compare: u32 = 0,
    hold: u32 = 0,
    prescale: i64 = 0,
};

/// The timers take the clocks lazily: `waiting` collects them until `quiet`, before which no timer can reach its compare value or overflow.
pub const Timers = struct {
    t: [4]Timer = @splat(.{}),
    waiting: i64 = 0,
    quiet: i64 = 0,
    vblank: bool = false,

    pub fn state(tm: *Timers, s: *State) void {
        inline for (.{ "count", "mode", "compare", "hold", "prescale" }) |name| {
            s.count(4);
            for (&tm.t) |*t| s.int(&@field(t, name));
        }
        s.count(3);
        s.ints(.{ &tm.waiting, &tm.quiet, &tm.vblank });
    }

    /// The bus clocks until the next compare or overflow.
    pub fn next(tm: *const Timers) i64 {
        return if (tm.quiet > tm.waiting) tm.quiet - tm.waiting else 1;
    }

    fn counts(tm: *const Timers, i: usize) bool {
        const m = tm.t[i].mode;
        // gate mode 0 on the vertical blank stops the count in it
        return m & tm_enable != 0 and !(tm.vblank and m & 0x3c == 12);
    }

    fn setQuiet(tm: *Timers) void {
        var quiet: i64 = 1 << 40;
        for (&tm.t, 0..) |*t, i| {
            const select: u5 = @intCast(t.mode & 3);
            if (!tm.counts(i) or select == 3) continue;
            const c: i64 = t.count;
            const k: i64 = t.compare;
            const ticks = if (k > c) k - c else 0x10000 - c;
            quiet = @min(quiet, (ticks << (select * 4)) - t.prescale);
        }
        tm.quiet = quiet;
    }
};

// ---- the timers, whose interrupts need the machine ----

pub fn timersAdvance(m: *Machine, clocks: i64) void {
    m.tm.waiting += clocks;
    if (m.tm.waiting >= m.tm.quiet) timersFlush(m);
}

pub fn timersFlush(m: *Machine) void {
    const tm = &m.tm;
    const clocks = tm.waiting;
    tm.waiting = 0;
    if (clocks != 0) {
        for (&tm.t, 0..) |*t, i| {
            const select: u5 = @intCast(t.mode & 3);
            if (!tm.counts(i) or select == 3) continue;
            t.prescale += clocks;
            const shift = select * 4;
            const ticks = t.prescale >> shift;
            t.prescale -= ticks << shift;
            if (ticks > 0) tick(m, i, ticks);
        }
    }
    tm.setQuiet();
}

pub fn timersHblank(m: *Machine) void {
    timersFlush(m);
    for (&m.tm.t, 0..) |*t, i| {
        if (t.mode & tm_enable == 0) continue;
        if (t.mode & 3 == 3) tick(m, i, 1);
        if (t.mode & 12 == 4 and t.mode & 0x30 != 0) t.count = 0;
    }
    m.tm.setQuiet();
}

pub fn timersVblank(m: *Machine, active: bool) void {
    timersFlush(m);
    m.tm.vblank = active;
    const edge: u32 = if (active) 0x10 else 0x20;
    for (&m.tm.t) |*t| {
        if (t.mode & tm_enable != 0 and t.mode & 12 == 12 and t.mode & edge != 0) t.count = 0;
    }
    m.tm.setQuiet();
}

fn tick(m: *Machine, i: usize, ticks: i64) void {
    const t = &m.tm.t[i];
    var left = ticks;
    var c: i64 = t.count;
    const k: i64 = t.compare;
    while (left > 0) {
        var step = 0x10000 - c;
        if (k > c) step = @min(step, k - c);
        step = @min(step, left);
        left -= step;
        c += step;
        if (c == k) {
            event(m, i, tm_compare);
            if (t.mode & 0x40 != 0) c = 0;
        }
        if (c == 0x10000) {
            c = 0;
            event(m, i, tm_overflow);
            if (k == 0) event(m, i, tm_compare);
        }
    }
    t.count = @intCast(c);
}

/// The enable bit of the interrupt is two below the flag.
fn event(m: *Machine, i: usize, flag: u32) void {
    const t = &m.tm.t[i];
    const rising = t.mode & flag == 0;
    t.mode |= flag;
    if (rising and t.mode & (flag >> 2) != 0) m.intc.raise(@intCast(int_timer0 + i));
}

fn timerRead(m: *Machine, a: u32) u32 {
    timersFlush(m);
    const i = (a >> 11) & 3;
    const t = &m.tm.t[i];
    return switch ((a >> 4) & 15) {
        0 => t.count,
        1 => t.mode,
        2 => t.compare,
        3 => if (i < 2) t.hold else 0,
        else => 0,
    };
}

fn timerWrite(m: *Machine, a: u32, v: u32) void {
    timersFlush(m);
    const t = &m.tm.t[(a >> 11) & 3];
    switch ((a >> 4) & 15) {
        0 => t.count = v & 0xffff,
        1 => t.mode = (v & 0x3ff) | (t.mode & 0xc00 & ~v),
        2 => t.compare = v & 0xffff,
        else => {},
    }
    m.tm.setQuiet();
}

// ---- the link to the IOP ----

const Ring = struct {
    at: u32 = 0,
    count: u32 = 0,
    data: [room]u32 = @splat(0),

    const room = 0x100000;

    pub inline fn push(r: *Ring, v: u32) void {
        r.data[(r.at + r.count) & (room - 1)] = v;
        if (r.count < room) r.count += 1;
    }

    pub inline fn pop(r: *Ring) u32 {
        const v = r.data[r.at];
        r.at = (r.at + 1) & (room - 1);
        r.count -%= 1;
        return v;
    }

    fn state(r: *Ring, s: *State) void {
        const n: u32 = @intCast(s.length(r.count, room));
        if (s.loading) {
            r.at = 0;
            r.count = n;
        }
        for (0..n) |i| s.int(&r.data[(r.at + i) & (room - 1)]);
    }
};

pub const Sif = struct {
    mscom: u32 = 0,
    smcom: u32 = 0,
    msflg: u32 = 0,
    smflg: u32 = 0,
    control: u32 = 0,
    bd6: u32 = 0,
    /// the words from the IOP and to it
    f0: Ring = .{},
    f1: Ring = .{},

    pub fn state(f: *Sif, s: *State) void {
        s.count(6);
        s.ints(.{ &f.mscom, &f.smcom, &f.msflg, &f.smflg, &f.control, &f.bd6 });
        f.f0.state(s);
        f.f1.state(s);
    }

    pub fn iopRead(f: *const Sif, offset: u32) u32 {
        return switch (offset) {
            0x00 => f.mscom,
            0x10 => f.smcom,
            0x20 => f.msflg,
            0x30 => f.smflg,
            0x40 => f.control,
            0x60 => f.bd6,
            else => 0,
        };
    }

    fn eeWrite(f: *Sif, offset: u32, v: u32) void {
        switch (offset) {
            0x00 => f.mscom = v,
            0x20 => f.msflg |= v,
            0x30 => f.smflg &= ~v,
            0x40 => f.control = v,
            0x60 => f.bd6 = v,
            else => {},
        }
    }
};

pub fn sifIopWrite(m: *Machine, offset: u32, v: u32) void {
    const f = &m.sif;
    switch (offset) {
        0x10 => {
            f.smcom = v;
            sifInterrupt(m);
        },
        0x20 => f.msflg &= ~v,
        0x30 => {
            f.smflg |= v;
            sifInterrupt(m);
        },
        0x40 => f.control = v,
        0x60 => f.bd6 = v,
        else => {},
    }
}

/// The SBUS interrupt, which also latches the counts of T0 and T1.
fn sifInterrupt(m: *Machine) void {
    timersFlush(m);
    m.tm.t[0].hold = m.tm.t[0].count;
    m.tm.t[1].hold = m.tm.t[1].count;
    m.intc.raise(int_sbus);
}

// ---- the registers that keep what was written ----

/// The registers that read back as written, and the two RDRAM devices.
pub const Sys = struct {
    regs: Kept = .{},
    rdram: [2]Kept = .{ .{}, .{} },
    vif_fifo: Quad = .{},

    fn read(y: *const Sys, a: u32) u64 {
        const v = y.regs.get(a);
        // the commands of the memory controller finish at once
        return if (a == 0x1000f430 or a == 0x1000f410) v & 0x7fffffff else v;
    }

    /// A command of MCH_RICM reaches the first RDRAM device whose id is its low 6 bits, or all of them for another value.
    fn write(y: *Sys, a: u32, v: u64) void {
        y.regs.put(a, v);
        if (a != 0x1000f430) return;
        const reg = low(u32, v >> 16) & 0xfff;
        const target = low(u32, v) & 63;
        const found: ?usize = for (&y.rdram, 0..) |*device_, i| {
            if (device_.get(0x21) & 63 == target) break i;
        } else null;
        if (v >> 28 == 0xb) {
            y.regs.put(0x1000f440, if (found) |i| y.rdram[i].get(reg) else 0);
        } else {
            const data = y.regs.get(0x1000f440);
            for (&y.rdram, 0..) |*device_, i| {
                if (found == null or found == i) device_.put(reg, data);
            }
        }
    }
};

// ---- the register map ----

/// What a physical address of the EE reaches outside the RAM.
const Device = enum { none, timer, ipu, gif, vif, vif_fifo, ipu_fifo, dmac, intc, sif, sys, vu_memory, gs, iop_ram, cdvd };

fn device(a: u32) Device {
    return switch (a) {
        0x10000000...0x10001fff => .timer,
        0x10002000...0x1000203f => .ipu,
        0x10003000...0x100030ff, 0x10006000...0x10006fff => .gif,
        0x10003800...0x10003fff => .vif,
        0x10004000...0x10005fff => .vif_fifo,
        0x10007000...0x1000701f => .ipu_fifo,
        0x10008000...0x1000efff, 0x1000f520, 0x1000f590 => .dmac,
        0x1000f000, 0x1000f010 => .intc,
        0x1000f200...0x1000f27f => .sif,
        0x1000f001...0x1000f00f, 0x1000f011...0x1000f1ff, 0x1000f280...0x1000f51f, 0x1000f521...0x1000f58f, 0x1000f591...0x1000ffff => .sys,
        0x1a000000...0x1a00ffff, 0x1f801400...0x1f8014ff, 0x1f803800...0x1f8038ff => .sys,
        0x11000000...0x1100ffff => .vu_memory,
        0x12000000...0x12001fff => .gs,
        0x1c000000...0x1c1fffff => .iop_ram,
        0x1f402000...0x1f40203f => .cdvd,
        else => .none,
    };
}

/// The 32-bit registers that byte and halfword accesses reach as a part of the aligned word.
fn isWord(a: u32) bool {
    return switch (device(a & ~@as(u32, 3))) {
        .timer, .intc, .dmac, .vif, .sif => true,
        .gif => a < 0x10003100,
        else => false,
    };
}

pub fn read(m: *Machine, a: u32, size: u32) u64 {
    if (a & 3 != 0 and size < 4 and isWord(a)) return get(m, a & ~@as(u32, 3), 4) >> @intCast((a & 3) * 8);
    if (a & 7 != 0 and device(a) == .gs) return gspriv.read(m, a & ~@as(u32, 7)) >> @intCast((a & 7) * 8);
    return get(m, a, size);
}

fn get(m: *Machine, a: u32, size: u32) u64 {
    switch (device(a)) {
        .timer => {
            m.syncDevices();
            return timerRead(m, a);
        },
        .dmac => {
            m.syncDevices();
            return m.dma.read(a);
        },
        .gif => {
            m.syncDevices();
            return gif.read(m, a);
        },
        .sif => {
            m.syncDevices();
            return m.sif.iopRead(a & 0xff);
        },
        .vif => return vif.read(m, a),
        .intc => return if (a == 0x1000f000) m.intc.stat | m.upcomingVblank() else m.intc.mask,
        .gs => return gspriv.read(m, a),
        .ipu => return ipu.read(m, a, size),
        .ipu_fifo => return ipu.readFifo(m, a),
        .vu_memory => {
            if (a >= 0x11008000) gspriv.sync(m);
            const p = vuMemory(m, a) orelse return 0;
            return if (size == 8) bits.load(u64, p, 0) else bits.load(u32, p, 0);
        },
        .iop_ram => {
            const p = m.iop.ram[a - 0x1c000000 ..];
            return switch (size) {
                1 => p[0],
                2 => bits.load(u16, p, 0),
                4 => bits.load(u32, p, 0),
                else => bits.load(u64, p, 0),
            };
        },
        .cdvd => return cdvd.read(m, a),
        .sys => return m.sys.read(a),
        .vif_fifo, .none => return 0,
    }
}

/// The word of a memory of a VU at a physical address.
fn vuMemory(m: *Machine, a: u32) ?[*]u8 {
    const words = switch (a) {
        0x11000000...0x11000fff => m.vu[0].code,
        0x11004000...0x11004fff => m.vu[0].data,
        0x11008000...0x1100bfff => m.vu[1].code,
        0x1100c000...0x1100ffff => m.vu[1].data,
        else => return null,
    };
    const all = std.mem.sliceAsBytes(words);
    return all.ptr + (a & (all.len - 1) & ~@as(usize, 3));
}

pub fn write(m: *Machine, a: u32, size: u32, v: u64) void {
    if (size < 4 and isWord(a)) {
        const at = a & ~@as(u32, 3);
        const shift: u6 = @intCast((a & 3) * 8);
        const mask = @as(u64, if (size == 1) 0xff else 0xffff) << shift;
        // the bytes that a narrow write does not cover clear nothing
        const old = if (device(at) == .intc or at == 0x1000e010) 0 else get(m, at, 4);
        return set(m, at, 4, (old & ~mask) | ((v << shift) & mask));
    }
    if (size < 8 and device(a) == .gs) {
        const at = a & ~@as(u32, 7);
        const shift: u6 = @intCast((a & 7) * 8);
        const mask = ((@as(u64, 1) << @intCast(size * 8)) - 1) << shift;
        const old = if (at & 0x1fff == 0x1000) 0 else gspriv.read(m, at);
        return gspriv.write(m, at, (old & ~mask) | ((v << shift) & mask));
    }
    set(m, a, size, v);
}

fn set(m: *Machine, a: u32, size: u32, v: u64) void {
    switch (device(a)) {
        .intc => m.intc.write(a, low(u32, v)),
        .gs => gspriv.write(m, a, v),
        .vu_memory => vuMemoryWrite(m, a, size, v),
        .sys => m.sys.write(a, v),
        .vif_fifo => if (m.sys.vif_fifo.write(a, size, v)) {
            m.syncDevices();
            vif.put(m, @intFromBool(a >= 0x10005000), m.sys.vif_fifo.q);
            m.shortenQuantum();
        },
        else => {
            m.syncDevices();
            if (setTimed(m, a, size, v)) m.shortenQuantum();
        },
    }
}

/// Writes to a device that the other processors can notice. Returns false for an address without one.
fn setTimed(m: *Machine, a: u32, size: u32, v: u64) bool {
    const w = low(u32, v);
    switch (device(a)) {
        .timer => timerWrite(m, a, w),
        .dmac => dmac.write(m, a, w),
        .gif => gif.write(m, a, size, v),
        .sif => m.sif.eeWrite(a & 0xff, w),
        .ipu => ipu.write(m, a, w),
        .ipu_fifo => ipu.writeFifo(m, a, size, v),
        .vif => vif.write(m, @intFromBool(a >= 0x10003c00), a & 0x3ff, w),
        .cdvd => cdvd.write(m, a, w),
        .iop_ram => {
            const p = m.iop.ram[a - 0x1c000000 ..];
            switch (size) {
                1 => p[0] = @truncate(v),
                2 => bits.store(u16, p, 0, @truncate(v)),
                4 => bits.store(u32, p, 0, w),
                else => bits.store(u64, p, 0, v),
            }
            m.iop_quiet = false;
        },
        else => return false,
    }
    return true;
}

fn vuMemoryWrite(m: *Machine, a: u32, size: u32, v: u64) void {
    const second = a >= 0x11008000;
    if (second) gspriv.sync(m);
    if (a < 0x11001000 or (second and a < 0x1100c000)) {
        const vu = &m.vu[@intFromBool(second)];
        const w = (a & 0x3fff) >> 2;
        vu.writeMicro(w, low(u32, v));
        if (size == 8) vu.writeMicro(w + 1, low(u32, v >> 32));
        return;
    }
    const p = vuMemory(m, a) orelse return;
    if (size == 8) bits.store(u64, p, 0, v) else bits.store(u32, p, 0, low(u32, v));
}

// ---- the physical accesses of the DMA ----

pub fn physRead64(m: *Machine, a: u32) u64 {
    if (a <= bus.ee_ram - 8) return bits.load(u64, m.bus.ram, a);
    if (a >= bus.scratch_base and a < bus.scratch_base + bus.scratch_size) return bits.load(u64, m.bus.scratch, a - bus.scratch_base);
    if (a >= 0x1fc00000 and a < 0x20000000) return bits.load(u64, m.bus.bios, a - 0x1fc00000);
    if (a >= 0x10000000 and a < 0x20000000) return read(m, a, 8);
    return 0;
}

pub fn physWrite64(m: *Machine, a: u32, v: u64) void {
    if (a <= bus.ee_ram - 8) {
        bits.store(u64, m.bus.ram, a, v);
    } else if (a >= bus.scratch_base and a < bus.scratch_base + bus.scratch_size) {
        bits.store(u64, m.bus.scratch, a - bus.scratch_base, v);
    } else if (a >= 0x10000000 and a < 0x20000000) {
        write(m, a, 8, v);
    }
}
